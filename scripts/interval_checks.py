"""Exercise periodic reference checks with independent mixed-transport responses."""
from contextlib import ExitStack
from pathlib import Path
import csv
import hashlib
import json
import math
import shutil
import subprocess
import sys
import tempfile

from series_checks import PLAN, RULES
from transport_checks import Bench, network, serial

INTERVAL = PLAN.with_name("interval.json")


def check_interval(binary, root):
    root.mkdir(parents=True)
    cases, pins = [], {}
    plan = json.loads(INTERVAL.read_bytes())
    bench = Bench()

    def cli(*args, status=0, error=None):
        p = subprocess.run([str(binary), *map(str, args)], capture_output=True, text=True,
                           encoding="utf8", timeout=45)
        assert p.returncode == status, (args, p.returncode, p.stdout[:400], p.stderr)
        if error:
            assert error in p.stderr and not p.stdout, (args, p.stderr, p.stdout[:200])
            return
        return json.loads(p.stdout)

    def write(file, value):
        file.write_text(json.dumps(value), encoding="utf8")
        return file

    def reject(name, *args, reason):
        cli(*args, status=1, error=reason)
        cases.append(name)

    layout = cli("screen-order", INTERVAL)
    pin = hashlib.sha256(INTERVAL.read_bytes()).hexdigest()
    assert layout["plan_sha256"] == pin
    slots = ["before", "sample-1", "sample-2", "check-2", "sample-3", "sample-4",
             "check-4", "sample-5", "sample-6", "check-6", "sample-7", "after"]
    assert [r["slot"] for r in layout["order"]] == slots
    assert [r["board"] for r in layout["order"] if r["role"] == "sample"] == plan["samples"]
    cases.extend(["order", "short-tail"])
    for bad in [0, -1, 1.5, 8, "2", True]:
        reject("invalid-"+repr(bad), "screen-order", write(root/"bad.json", dict(plan, every=bad)),
               reason="cadence")
    reject("old-format", "screen-order", PLAN.with_name("screen.json"), reason="v2")
    for step, size in [(1, 65), (32, 34)]:
        path = write(root/"largest.json", dict(plan, samples=[f"B{i}" for i in range(32)], every=step))
        assert len(cli("screen-order", path)["order"]) == size
        cases.append(f"order-32-by-{step}")

    pool = root/"pool"
    pool.mkdir()
    with ExitStack() as stack:
        bindings = {r: stack.enter_context(serial(bench, r, "crlf") if r == "meter"
                                          else network(bench, r, r == "load")) for r in bench.ids}
        endpoints = write(pool/"ports.json", dict(format="moonscpi-bench-layout-v1", roles=bindings))
        ready = pool/"ready.json"
        approved = cli("bench-ready", PLAN, endpoints, ready)["sha256"]

        def take(slot, board, drop=20, ripple=3):
            rules = write(pool/"rules.json", dict(json.loads(RULES.read_bytes()), board=board, rounds=2))
            v = 5-drop/1000
            bench.override["meter", "FETC?"] = (",".join([f"{v:.6f}"]*3)+"\r\n").encode()
            bench.override["scope", ":WAV:DATA?"] = b"#14\x0a\x0b\x0a"+bytes([10+ripple])+b"\n"
            cli("series-run", ready, approved, rules, pool/slot)
            bench.override.clear()

        take("bad-opening", "REF-01", 24)
        for row in layout["order"]:
            slot, board = row["slot"], row["board"]
            take(slot, board)
            if slot == "sample-1":
                take("low", board, 16)
            if slot == "check-2":
                take("plus-one", board, 21)
            if slot == "check-4":
                take("plus-two", board, 22)
                take("noisy-rail", board, ripple=4)
            if slot == "sample-7":
                take("repeat-low", board, 16)
        assert bench.commands.count(("meter", "FETC?")) == 36

    def stage(name, changes=None, count=None):
        folder = root/name
        folder.mkdir()
        for slot in slots[:count]:
            shutil.copytree(pool/(changes or {}).get(slot, slot), folder/slot)
        return folder

    def evaluate(name, changes, status):
        folder = stage(name, changes)
        index = folder/"index.json"
        result = cli("screen-index", folder, INTERVAL, index)
        pins[name] = result["sha256"]
        args = [folder, index, pins[name], folder/"result"]
        report = cli("screen-run", *args, status=status)
        assert report == cli("screen-verify", *args, status=status)
        assert report["format"] == "moonscpi-screen-report-v2" and report["status"] == status
        assert report["distinct_boards"] == 6
        assert [len(w["samples"]) for w in report["sections"]] == [2, 2, 2, 1]
        assert report["sections"][-1]["samples"][0]["attempt"] == 2
        with (folder/"result/retest.csv").open(encoding="utf8", newline="") as f:
            todo = list(csv.DictReader(f))
        cases.append(name)
        return report, todo

    good, todo = evaluate("healthy", {}, 0)
    assert not todo and not good["retest_boards"]
    review, todo = evaluate("review", {"sample-1":"low"}, 2)
    assert review["review_boards"] == ["DUT-A"] and todo[0]["action"] == "RECHECK_BOARD"
    changes = {"check-4":"plus-two", "sample-1":"low"}
    mixed, todo = evaluate("interior", changes, 1)
    assert [r["status"] for r in mixed["sections"]] == [2, 1, 1, 0]
    assert mixed["hold_boards"] == ["DUT-C", "DUT-D", "DUT-E", "DUT-F"]
    assert mixed["review_boards"] == ["DUT-A"] and len(todo) == 5
    assert [t["slot"] for t in todo[1:]] == ["sample-3","sample-4","sample-5","sample-6"]
    assert all(t["action"] == "CHECK_BENCH_FIRST" for t in todo[1:])
    assert mixed["sections"][3]["samples"][0]["decision"] == "PASS"
    assert all(not row["metrics"] for w in mixed["sections"][1:3] for row in w["samples"])
    cases.extend(["hold-over-review", "unaffected-section", "retain-earlier-hold", "hide-invalid-deltas"])
    twice, todo = evaluate("repeat", dict(changes, **{"sample-7":"repeat-low"}), 1)
    assert twice["retest_boards"].count("DUT-C") == 1
    assert [x["attempt"] for x in todo if x["board"]=="DUT-C"] == ["1","2"]
    drift, _ = evaluate("cumulative", {"check-2":"plus-one","check-4":"plus-two"}, 1)
    second = drift["sections"][1]
    assert not second["checks"][0]["shifted"] and second["anchor"][0]["anchor_failed"]
    assert math.isclose(second["anchor"][0]["closing_delta_mv"], 2, abs_tol=1e-9)
    assert drift["sections"][0]["status"] == 0
    ripple, _ = evaluate("ripple", {"check-4":"noisy-rail"}, 1)
    assert ripple["sections"][1]["checks"][1]["after_outside"]
    failed, _ = evaluate("bad-anchor", {"before":"bad-opening"}, 1)
    assert all(w["status"] == 1 for w in failed["sections"])

    work = stage("progress", count=0)
    for i, slot in enumerate(slots):
        step = cli("screen-next", work, INTERVAL, pin)
        assert step["action"] == "COLLECT" and step["next"] == layout["order"][i]
        if i == 3:
            assert step["closed_sections"] == 0 and step["pending_samples"] == ["sample-1","sample-2"]
        if i == 4:
            assert step["closed_sections"] == 1 and step["review_boards"] == ["DUT-A"]
        shutil.copytree(pool/("low" if slot == "sample-1" else slot), work/slot)
    assert cli("screen-next", work, INTERVAL, pin)["action"] == "INDEX"
    cases.extend(["next-board", "pending-until-checked", "provisional-review", "ready-to-index"])
    for name, count, subst in [("stop-first",1,{"before":"bad-opening"}),("stop-mid",7,changes)]:
        state = cli("screen-next", stage(name, subst, count), INTERVAL, pin, status=1)
        assert state["action"] == "STOP" and state["next"] is None
        cases.append(name)
    reject("wrong-plan", "screen-next", work, INTERVAL, "f"*64, reason="plan SHA")
    reject("wrong-board", "screen-next", stage("wrong", {"sample-1":"sample-2"},2),
           INTERVAL,pin,reason="wrong board")
    incomplete=stage("gap",count=1)
    shutil.copytree(pool/"sample-2",incomplete/"sample-2")
    reject("gap","screen-next",incomplete,INTERVAL,pin,reason="gap")
    (incomplete/"sample-1").mkdir()
    reject("partial","screen-next",incomplete,INTERVAL,pin,reason="unfinished slot")
    (work/"check-7").mkdir()
    reject("extra","screen-index",work,INTERVAL,work/"bad-index.json",reason="unexpected screening slot")
    reused=stage("duplicate",{"check-2":"before"},4)
    reject("duplicate","screen-next",reused,INTERVAL,pin,reason="reused")
    moved = root/"moved"
    shutil.copytree(root/"interior",moved)
    args=[moved,moved/"index.json",pins["interior"],moved/"result"]
    assert cli("screen-verify",*args,status=1)==mixed
    cases.append("relocated")
    reject("no-overwrite","screen-run",*args,reason="new output")
    for file, reason in [("index.json","index SHA"), ("check-4/report.json","series SHA"),
                         ("result/report.json","output mismatch"),("result/samples.csv","output mismatch"),
                         ("result/retest.csv","output mismatch")]:
        path = moved/file
        original = path.read_bytes()
        path.write_bytes(original+b" ")
        reject("tamper-"+file,"screen-verify",*args,reason=reason)
        path.write_bytes(original)
    assert cli("screen-verify",*args,status=1)==mixed
    write(root/"summary.json",dict(cases=cases,pins=pins,rounds=36))
    print("PASS intervals:",len(cases),"checks, partial guidance, cumulative drift and targeted retests")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        check_interval(Path(sys.argv[1]).resolve(),Path(folder)/"interval")
