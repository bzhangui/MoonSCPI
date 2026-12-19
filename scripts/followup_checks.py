"""Exercise the retest workflow with two independently acquired, pinned lots."""
from contextlib import ExitStack
from pathlib import Path
import csv
import hashlib
import json
import shutil
import subprocess
import sys
import tempfile

from series_checks import PLAN, RULES
from transport_checks import Bench, network, serial

EXAMPLE = PLAN.with_name("followup.json")


def check_followup(binary, root):
    root.mkdir(parents=True)
    bench = Bench()
    cases, pins = [], {}

    def run(*args, status=0, error=None):
        p = subprocess.run([str(binary), *map(str, args)], capture_output=True, text=True,
                           encoding="utf8", timeout=60)
        assert p.returncode == status, (args, p.returncode, p.stdout[:400], p.stderr)
        if error:
            assert not p.stdout and error in p.stderr, (args, p.stderr)
            return
        return json.loads(p.stdout)

    def reject(label, *args, reason):
        run(*args, status=1, error=reason)
        cases.append(label)

    def write(path, value):
        path.write_text(json.dumps(value), encoding="utf8")
        return path

    def digest(path):
        return hashlib.sha256(path.read_bytes()).hexdigest()

    def replace_test(file, label, *args, reason):
        saved = file.read_bytes()
        file.write_bytes(saved+b" ")
        try:
            reject(label, *args, reason=reason)
        finally:
            file.write_bytes(saved)

    def index(folder, plan):
        target = folder/"index.json"
        pin = run("screen-index", folder, plan, target)["sha256"]
        assert pin == digest(target)
        pins[folder.name] = pin
        return folder, target, pin

    with ExitStack() as stack:
        roles = {r: stack.enter_context(serial(bench, r, "crlf") if r == "meter"
                                       else network(bench, r, r == "load")) for r in bench.ids}
        layout = write(root/"layout.json", dict(format="moonscpi-bench-layout-v1", roles=roles))

        def ready(name, value):
            bench.override["meter","RANG?"] = value
            f = root/(name+".json")
            pin = run("bench-ready", PLAN, layout, f)["sha256"]
            return f, pin

        kit = root/"kit"

        def acquire(name, plan, approved, drops, *, use_kit=False, delay=0):
            folder = root/name
            folder.mkdir()
            order = run("screen-order", plan)["order"]
            for row in order:
                slot = row["slot"]
                mv = drops.get(slot,20)
                v = 5-mv/1000
                bench.override["meter","FETC?"] = (",".join([f"{v:.6f}"]*3)+"\r\n").encode()
                rules = kit/("rules-"+slot+".json") if use_kit else write(
                    root/"temp-rules.json",dict(json.loads(RULES.read_bytes()), board=row["board"],
                                                rounds=2,interval_ms=delay))
                run("series-run", *approved, rules, folder/slot)
            return folder

        old = ready("original", b"10\r\n")
        early_plan = write(root/"early-plan.json",dict(json.loads(EXAMPLE.read_bytes()),
                                                       samples=["DUT-A","DUT-B","DUT-C"]))
        early = acquire("early", early_plan, old, {})
        first = acquire("original-lot", EXAMPLE, old,
                        {"sample-1":16,"check-2":22,"sample-5":16})
        source = index(first, EXAMPLE)
        base = run("screen-run", *source, root/"screen", status=1)
        assert base["hold_boards"]==["DUT-B","DUT-C"] and base["review_boards"]==["DUT-A","DUT-B"]
        # An edited spreadsheet must not influence planning.
        original_csv=(root/"screen/retest.csv").read_bytes()
        (root/"screen/retest.csv").write_text("DUT-D,REVIEW\n")
        manifest = run("retest-plan", *source, kit)
        (root/"screen/retest.csv").write_bytes(original_csv)
        assert manifest == json.loads((kit/"order.json").read_bytes())
        assert manifest["source_sha256"]==source[2] and manifest["required"]
        assert [r["board"] for r in manifest["causes"]]==["DUT-A","DUT-B","DUT-C"]
        assert manifest["causes"][1]==dict(board="DUT-B", held_slots=[2], review_slots=[5])
        plan=kit/"plan.json"
        generated=json.loads(plan.read_bytes())
        assert generated["retest_of"]==source[2] and generated["every"]==1
        assert manifest["plan_sha256"]==digest(plan)
        assert len(manifest["order"])==7
        for entry in manifest["order"]:
            rule=kit/entry["rules"]
            assert entry["sha256"]==digest(rule)
            assert json.loads(rule.read_bytes())==dict(json.loads(RULES.read_bytes()),board=entry["board"],rounds=2)
        cases.extend(["ignore-csv","first-finding-order","both-causes","skip-normal","kit-digests","per-board-rules"])
        reject("no-overwrite","retest-plan",*source,kit,reason="new output")
        reject("bad-source-pin","retest-plan",*source[:2],"f"*64,root/"invalid",reason="index SHA")
        drift=ready("drift",b"11\r\n")
        reject("range-change","retest-check",*source,kit,*drift,reason="readiness drift")
        layout.write_bytes(layout.read_bytes()+b" ")
        moved=ready("moved-layout",b"10\r\n")
        reject("layout-change","retest-check",*source,kit,*moved,reason="layout changed")
        layout.write_bytes(layout.read_bytes()[:-1])
        repeat_ready=ready("repeat-ready",b"1.0E1\r\n")
        calls=len(bench.commands)
        check=["retest-check",*source,kit,*repeat_ready]
        assert run(*check)["checked"]
        assert len(bench.commands)==calls
        cases.extend(["equivalent-numbers","offline-preflight"])
        reject("bad-ready-pin",*check[:-1],"e"*64,reason="readiness SHA")
        for file in ["plan.json","order.json","rules-sample-2.json","rules-after.json"]:
            replace_test(kit/file,"kit-"+file,*check,reason="changed retest kit")
        folders={}
        for name, drops in [("cleared",{}),("again",{"sample-1":16,"sample-3":24}),
                            ("held",{"check-1":22,"sample-3":16})]:
            folder=acquire(name, plan, repeat_ready, drops, use_kit=True)
            folders[name]=index(folder,plan)
        changed=index(acquire("different-delay",plan,repeat_ready,{},delay=1),plan)
        bench.override["meter","RANG?"]=b"11\r\n"
        different=index(acquire("different-ready",plan,drift,{},use_kit=True),plan)
        assert bench.commands.count(("meter","FETC?"))==106
    # All comparison and verification commands below run with the instruments stopped.
    args=["retest-compare",*source]
    for name, repeated, reason in [
        ("backdated",index(early,plan),"start after"),("policy-change",changed,"rules changed"),
        ("replay-drift",different,"readiness drift")]:
        reject(name,*args,*repeated,root/"invalid",reason=reason)
    assert not (root/"invalid").exists()
    assert run("retest-plan",*folders["cleared"],root/"empty")["required"] is False
    assert not (root/"empty").exists()
    cases.append("no-work")
    reports={}
    for name,code,outcomes,pending in [
        ("cleared",0,["PASS_AFTER_REVIEW","PASS_AFTER_REVIEW","PASS_AFTER_HOLD"],[]),
        ("again",2,["REVIEW_AGAIN","PASS_AFTER_REVIEW","NEW_REVIEW"],["DUT-A","DUT-C"]),
        ("held",1,["BENCH_HOLD","BENCH_HOLD","NEW_REVIEW"],["DUT-A","DUT-B","DUT-C"])]:
        out=root/("comparison-"+name)
        result=run(*args,*folders[name],out,status=code)
        assert result==run("retest-verify",*source,*folders[name],out,status=code)
        assert result["source_status"]==1 and result["status"]==code and result["pending"]==pending
        assert [r["outcome"] for r in result["results"]]==outcomes
        assert [x["decision"] for x in result["results"][1]["history"]]==["HOLD","REVIEW"]
        with (out/"outcomes.csv").open(encoding="utf8",newline="") as file:
            rows=list(csv.DictReader(file))
        assert [r["outcome"] for r in rows]==outcomes
        assert rows[1]["held_slots"]=="2" and rows[1]["review_slots"]=="5"
        cases.append(name)
        reports[name]=result
    cases.extend(["history-retained","outcomes-csv","hold-precedence","repeat-failure","first-valid-failure"])
    verified=folders["cleared"]
    reject("comparison-no-overwrite",*args,*verified,root/"comparison-cleared",reason="new output")
    for name in ["wrong-parent","loose","missing-parent"]:
        meta=json.loads(verified[1].read_bytes())
        if name=="loose":
            meta["plan"]["limits"]["drop"]["max_mean_delta_mv"]=100
        elif name=="missing-parent":
            del meta["plan"]["retest_of"]
        else:
            meta["plan"]["retest_of"]="a"*64
        other=write(root/(name+".json"),meta)
        reject(name,*args,verified[0],other,digest(other),root/"invalid",reason="does not match")
    for name, boards in [("wrong-board",["DUT-A","DUT-B","DUT-D"]),
                         ("wrong-order",["DUT-B","DUT-A","DUT-C"])]:
        meta=json.loads(verified[1].read_bytes())
        meta["plan"]["samples"]=boards
        other=write(root/(name+".json"),meta)
        reject(name,*args,verified[0],other,digest(other),root/"invalid",reason="wrong board")
    reject("bad-repeat-pin",*args,*verified[:2],"d"*64,root/"invalid",reason="index SHA")
    moved=root/"relocated"
    for folder in [first,verified[0],root/"comparison-cleared"]:
        shutil.copytree(folder,moved/folder.name)
    old2=moved/first.name
    new2=moved/verified[0].name
    output=moved/"comparison-cleared"
    verify=["retest-verify",old2,old2/"index.json",source[2],new2,new2/"index.json",verified[2],output]
    assert run(*verify)==reports["cleared"]
    cases.append("relocate")
    for folder in [old2,new2]:
        replace_test(folder/"sample-1/report.json","tamper-"+folder.name,*verify,reason="series SHA")
        archive=folder/"sample-1/round-1.zip"
        saved=archive.read_bytes()
        archive.write_bytes(saved[:9])
        p=subprocess.run([str(binary),*map(str,verify)],capture_output=True,timeout=60)
        assert p.returncode==1 and p.stderr and not p.stdout
        archive.write_bytes(saved)
        cases.append("truncated-"+folder.name)
    for file in ["report.json","outcomes.csv"]:
        replace_test(output/file,"alter-"+file,*verify,reason="comparison mismatch")
    assert run(*verify)==reports["cleared"]
    write(root/"summary.json",dict(cases=cases,pins=pins,rounds=106))
    print("PASS followup:",len(cases),"checks, targeted plans, repeat acquisition and portable comparison")


if __name__=="__main__":
    with tempfile.TemporaryDirectory() as folder:
        check_followup(Path(sys.argv[1]).resolve(),Path(folder)/"followup")
