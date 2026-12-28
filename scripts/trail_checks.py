"""Confirmation handover tests sharing the four-role confirmation bench."""
import csv
from lot_checks import read, write


def exercise_trails(base, run, begin, capture, pairs, approve, bench, pins, counts):
    cases, reports = [], {}
    invalid = base / "invalid"
    previous = set(pins)

    def reject(label, *args, error):
        run(*args, code=1, error=error)
        assert not invalid.exists()
        cases.append(label)

    def args(names, mode="alerts", sources=("source",)):
        return [mode, *pairs(*sources), "--runs", *pairs(*names)]

    def export(label, names, status, remaining, mode="alerts", sources=("source",), limit=False):
        folder = base / ("trail-" + label)
        inputs = args(names, mode, sources)
        r = run("lot-confirm-status", *inputs, code=status)
        assert r == run("lot-confirm-close", mode, folder, *inputs[1:], code=status)
        assert r == read(folder / "report.json")
        assert r["format"] == "moonscpi-confirmation-trail-v1" and r["status"] == status
        assert [e["checkpoint"] for e in r["attempts"]] == [pins[n] for n in names]
        assert r["checkpoints"] == [pins[n] for n in sources]
        assert r["archived_rounds"] == sum(counts[n] for n in names)
        assert r["unresolved_slots"] == [f"sample-{i}" for i in remaining]
        expected = "LIMIT" if limit else "RECHECK_BENCH" if remaining else "REVIEW" if status else "PASS"
        assert r["action"] == expected
        n = 0 if limit else len(remaining)
        assert r["next_rounds"] == (2*(2*n+1) if n else 0)
        with (folder / "next.csv").open(newline="") as f:
            order = list(csv.DictReader(f))
        assert len(order) == len(r["next_order"]) == r["next_rounds"] // 2
        for step, record in zip(order, r["next_order"], strict=True):
            assert step == dict(slot=record["slot"], board=record["board"],
                                original_slot=record.get("original_slot", ""), rounds="2")
        assert all(s["board"] == "REF-01" for s in order[::2])
        assert [s["original_slot"] for s in order[1::2]] == (r["unresolved_slots"] if n else [])
        with (folder / "history.csv").open(newline="") as f:
            records = list(csv.DictReader(f))
        assert len(records) == sum(len(row["history"]) for row in r["rows"])
        for row in r["rows"]:
            items = [a for a in records if a["original_slot"] == row["original_slot"]]
            assert [a["finding"] for a in items] == [x["finding"] for x in row["history"]]
            assert [int(a["attempt"]) for a in items] == list(range(1,len(items)+1))
            assert items[-1]["outcome"] == row["outcome"]
            assert items[-1]["next_slot"] == (row["next_slot"] or "")
            assert all(x["finding"] not in ("REVIEW","WATCH","PASS") for x in row["history"][:-1])
        page = (folder / "handover.html").read_text(encoding="utf8")
        assert all(pins[name] in page for name in names) and expected in page and "<script" not in page
        cases.extend(label+"-"+key for key in ("status","checkpoints","rounds","pending","order","history","html"))
        reports[label] = dict(sources=list(sources), mode=mode, runs=names[:], status=status)
        return r

    def resume(name, names, mode="alerts", sources=("source",)):
        state = run("lot-confirm-resume", mode, *approve(name), base/name, *args(names,mode,sources)[1:])
        assert state["planned_rounds"] == run("lot-confirm-status", *args(names,mode,sources), code=1)["next_rounds"]
        cases.append(name+"-schedule")
        return state

    capture("interrupted", begin("interrupted"), {"sample-1":24, "check-3":24}, 1)
    a = ["interrupted"]
    first = export("first",a,1,[5,1,2])
    assert first["review_slots"] == ["sample-3"] and first["archived_rounds"] == 14
    assert [s["board"] for s in first["next_order"][1::2]] == ["A","A","B"]
    reject("missing-delimiter","lot-confirm-status","alerts",*pairs("source",*a),error="before --runs")
    reject("duplicate-delimiter","lot-confirm-status",*args(a),"--runs",error="duplicate --runs")
    reject("empty-runs","lot-confirm-status",*args([]),error="one to nine")
    reject("wrong-mode","lot-confirm-status",*args(a,"review"),error="ancestry")
    reject("bad-source","lot-confirm-status",*args(a,"alerts",("quiet",)),error="ancestry")
    reject("wrong-pin","lot-confirm-status",*args(a)[:-1],"f"*64,error="stale lot")
    reject("repeat","lot-confirm-status",*args(a+a),error="duplicate confirmation")
    bench.override["meter","RANG?"] = b"11\r\n"
    changed = approve("trail-drift")
    bench.override.clear()
    reject("drift","lot-confirm-resume","alerts",*changed,invalid,*args(a)[1:],error="readiness drift")
    reject("bad-ready","lot-confirm-resume","alerts",changed[0],"f"*64,invalid,*args(a)[1:],error="input SHA")
    sheet = base/"trail-first/next.csv"
    saved = sheet.read_bytes()
    sheet.write_bytes(b"sample-1,WRONG\n")
    state = resume("resume1",a)
    sheet.write_bytes(saved)
    assert read(base/"resume1/plan.json")["samples"] == ["A","A","B"]
    reject("unfinished","lot-confirm-status",*args(a),base/"resume1",state["checkpoint"],error="unfinished lot")
    reject("wrong-board","lot-step",base/"resume1",state["checkpoint"],"--confirm","before","A",
           error="confirmation mismatch")
    capture("resume1",state,{"sample-1":18},1,fault="sample-2")
    b = a+["resume1"]
    second = export("second",b,1,[1,2])
    assert second["watch_slots"] == ["sample-5"] and second["review_slots"] == ["sample-3"]
    assert second["rows"][3]["latest"] == "FAILED" and second["archived_rounds"] == 21
    assert "OUTP?" in second["attempts"][-1]["failed_capture"]["errors"]["supply"]
    capture("resume2",resume("resume2",b),{},1,fault="check-1")
    c = b+["resume2"]
    third = export("third",c,1,[1,2])
    assert third["rows"][3]["latest"] == "PENDING" and third["archived_rounds"] == 26
    capture("finish",resume("finish",c),{},0)
    final = export("finish",c+["finish"],2,[])
    assert final["attempts"][-1]["status"] == 0 and final["review_slots"] == ["sample-3"]
    assert final["watch_slots"] == ["sample-5"] and final["archived_rounds"] == 36
    assert [x["slot"] for x in final["rows"][3]["history"]] == ["sample-4","sample-2","sample-1","sample-1"]
    assert [x["finding"] for x in final["rows"][3]["history"]] == ["UNTESTED","FAILED","PENDING","PASS"]
    assert len(final["rows"][0]["history"]) == 1
    capture("new-review",resume("new-review",c),{"sample-2":24},2)
    branch = export("branch",c+["new-review"],2,[])
    assert branch["review_slots"] == ["sample-3","sample-2"]
    assert branch["rows"][-1]["outcome"] == "NEW_REVIEW"
    reject("extend-finished","lot-confirm-resume","alerts",*approve("extra"),invalid,
           *args(c+["finish"])[1:],error="already complete")
    reject("append-finished","lot-confirm-status",*args(c+["finish","new-review"]),error="already complete")
    reject("skip-attempt","lot-confirm-status",*args(b+["finish"]),error="ancestry")
    reject("wrong-branch","lot-confirm-status",*args(["hold","resume1"]),error="ancestry")
    reject("omitted-start","lot-confirm-status",*args(["resume1"]),error="ancestry")
    capture("fixed",resume("fixed",["failed"]),{},0)
    assert export("fixed",["failed","fixed"],0,[])["review_slots"] == []
    sources = ("stop","retry")
    capture("linked", begin("linked","review",sources),{},1,fault="sample-1")
    capture("linked-finish",resume("linked-finish",["linked"],"review",sources),{},0)
    linked = export("linked",["linked","linked-finish"],0,[],"review",sources)["rows"][0]
    assert linked["original_slot"] == "sample-3" and linked["before"]["lot"] == 2
    assert linked["before"]["slot"] == "sample-2" and linked["latest"] == "PASS"
    limit = c[:]
    for i in range(3,9):
        name = f"unavailable-{i}"
        capture(name,resume(name,limit),{},1,fault="before")
        limit.append(name)
    blocked = export("limit",limit,1,[1,2],limit=True)
    assert not blocked["next_order"] and all(r["next_slot"] is None for r in blocked["rows"])
    reject("limit","lot-confirm-resume","alerts",*approve("over-limit"),invalid,*args(limit)[1:],error="eight confirmation")
    reject("too-many","lot-confirm-status",*args(limit+["finish"]),error="one to nine")
    reject("overwrite","lot-confirm-close","alerts",base/"trail-first",*args(a)[1:],error="new output")
    cases.extend(["priority","untrusted-sheet","frozen-review","kept-watch","supply-preflight-failure",
                  "pending-reference","route","new-review","double-remap"])
    return dict(cases=cases, reports=reports, archives={n:counts[n] for n in pins if n not in previous})


def replay_trails(base, run, pairs, trail):
    cases = trail["cases"]

    def params(name):
        info = trail["reports"][name]
        return ["lot-confirm-close-verify",info["mode"],base/("trail-"+name),
                *pairs(*info["sources"]),"--runs",*pairs(*info["runs"])]

    for label,spec in trail["reports"].items():
        cmd = params(label)
        assert run(*cmd,code=spec["status"]) == read(cmd[2]/"report.json")
        cases.append(label+"-relocated")
    cmd = params("finish")
    run(*cmd[:-2],*pairs("new-review"),code=1,error="output mismatch")
    cases.append("swapped-branch")
    for f in ["history.csv","next.csv","report.json","handover.html"]:
        target = cmd[2]/f
        raw = target.read_bytes()
        target.write_bytes(raw+b" ")
        run(*cmd,code=1,error="output mismatch")
        target.write_bytes(raw)
        cases.append("changed-"+f)
    # The original 22.4 mV sample differs from all four targets
    # (21.8, 24, 18 and 20 mV), independently of clock resolution.
    substitute = (base / "source/sample-3/round-1.zip").read_bytes()
    for name in ["source","interrupted","resume1","finish"]:
        target = base/name/"sample-1/round-1.zip"
        raw = target.read_bytes()
        assert substitute != raw, name
        try:
            target.write_bytes(substitute)
            run(*cmd,code=1,error="chain or plan mismatch")
        finally:
            target.write_bytes(raw)
        cases.append("substituted-"+name)
    assert run(*cmd,code=2)==read(cmd[2]/"report.json")
    assert len(cases)==len(set(cases)) and len(cases)>=100
    write(base.parent/"trail-summary.json",trail)
    print("PASS confirmation trail:",len(cases),"checks,",sum(trail["archives"].values()),
          "additional archives,",len(trail["reports"]),"reports")
