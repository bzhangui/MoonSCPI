"""Priority confirmation on real loopback transports with disconnected replay."""
from contextlib import ExitStack
import csv
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from trail_checks import exercise_trails, replay_trails
from lot_checks import digest, read, write
from recovery_checks import SCHEDULE
from series_checks import PLAN, RULES
from transport_checks import Bench, network, serial


def check_confirmation(binary, root):
    root.mkdir(parents=True)
    bench = Bench()
    pins, counts, reports, cases = {}, {}, {}, []
    base = root / "lots"
    base.mkdir()
    invalid = root / "unexpected"

    def run(*args, code=0, error=None):
        n = len(bench.commands)
        p = subprocess.run([binary, *map(str, args)], capture_output=True, timeout=60,
                           text=True, encoding="utf8")
        assert p.returncode == code, (args, p.returncode, p.stderr[:300], p.stdout[:150])
        if error or args[0] not in ("bench-ready", "lot-step"):
            assert len(bench.commands) == n, ("unexpected queries", args)
        if error:
            assert not p.stdout and error in p.stderr, (args, p.stderr)
        else:
            assert not p.stderr, (args, p.stderr)
            return json.loads(p.stdout)

    def reject(label, *args, error):
        run(*args, error=error, code=1)
        assert not invalid.exists()
        cases.append(label)

    def pairs(*names):
        return [v for n in names for v in (base / n, pins[n])]

    def capture(name, state, drops, status, fault=None, pause=None):
        while state["next"]:
            step = state["next"]
            slot, board = step["slot"], step["board"]
            mv = drops.get(slot, 20)
            v = f"{5 - mv/1000:.7f}"
            bench.override["meter", "FETC?"] = (",".join([v]*3) + "\r\n").encode()
            if slot == fault:
                bench.override["supply", "OUTP?"] = b"0\n"

            def advance(*flags, code):
                return run("lot-step", base / name, state["checkpoint"], "--confirm", slot,
                           board, *flags, code=code)

            if slot == pause:
                previous = state["checkpoint"]
                state = advance("--rounds", 1, code=3)
                assert state["next_round"] == 2
                reject("resume-stale", "lot-step", base / name, previous, "--confirm",
                       slot, board, error="stale lot")
                cases.append("resume")
            stop = slot == fault or (slot.startswith("check-") and mv == 24)
            state = advance(code=1 if stop else status if slot == "after" else 0)
            bench.override.clear()
        assert state["screen_status"] == status
        pins[name], counts[name] = state["checkpoint"], state["archived_rounds"]

    with ExitStack() as stack:
        roles = {r: stack.enter_context(serial(bench, r, "crlf") if r == "meter"
                                        else network(bench, r, r == "load")) for r in bench.ids}
        layout = write(root / "layout.json", dict(format="moonscpi-bench-layout-v1", roles=roles))
        rules = write(root / "rules.json", dict(read(RULES), rounds=2))

        def approve(label):
            path = root / (label + "-ready.json")
            return path, run("bench-ready", PLAN, layout, path)["sha256"]

        def initial(name, boards):
            plan = write(root / (name + ".json"), dict(read(SCHEDULE), samples=boards, every=1))
            return run("lot-init", *approve(name), plan, digest(plan), rules, digest(rules), base / name)

        boards = ["A", "B", "A", "C", "A", "B"]
        start = initial("source", boards)
        reject("unfinished-source", "lot-confirm-plan", "alerts", base / "source",
               start["checkpoint"], error="unfinished lot")
        capture("source", start, {"sample-1": 21.8, "sample-2": 18, "sample-3": 22.4,
                                  "sample-4": 24, "sample-5": 16}, 2)
        assert counts["source"] == 26
        source = pairs("source")
        preview = {}
        for mode, indexes in [("review", [3, 4, 5]), ("alerts", [3, 4, 5, 1, 2])]:
            plan = run("lot-confirm-plan", mode, *source)
            preview[mode] = plan
            assert plan["positions"] == len(indexes) and plan["required"]
            assert plan["planned_rounds"] == 2 * (2 * len(indexes) + 1)
            assert [s["original_slot"] for s in plan["order"][1::2]] == [f"sample-{i}" for i in indexes]
            assert [s["board"] for s in plan["order"][1::2]] == [boards[i-1] for i in indexes]
            assert all(s["reference"] and s["board"] == "REF-01" for s in plan["order"][::2])
            cases.extend([mode+"-"+k for k in ("count", "rounds", "original", "board", "references")])
        assert preview["review"]["binding"] != preview["alerts"]["binding"]
        reject("unknown-mode", "lot-confirm-plan", "all", *source, error="mode must")
        reject("bad-pin", "lot-confirm-plan", "alerts", source[0], "f"*64, error="stale lot")
        bench.override["meter", "RANG?"] = b"11\r\n"
        changed = approve("changed")
        bench.override.clear()
        reject("drift", "lot-confirm-start", "alerts", *changed, invalid, *source, error="readiness drift")
        reject("wrong-ready", "lot-confirm-start", "review", changed[0], "a"*64,
               invalid, *source, error="input SHA")

        def begin(name, mode="alerts", sources=("source",)):
            state = run("lot-confirm-start", mode, *approve(name), base / name, *pairs(*sources))
            plan = run("lot-confirm-plan", mode, *pairs(*sources))
            assert state["planned_rounds"] == plan["planned_rounds"]
            schedule = read(base / name / "plan.json")
            assert schedule["confirmation_of"] == plan["binding"] and schedule["every"] == 1
            assert schedule["samples"] == [s["board"] for s in plan["order"][1::2]]
            assert digest(base / name / "template.json") == digest(rules)
            if name in ("clean", "mixed", "watch", "hold", "failed", "chain"):
                cases.append(name+"-binding")
            return state

        state = begin("clean", "review")
        reject("wrong-board", "lot-step", base / "clean", state["checkpoint"],
               "--confirm", "before", "A", error="confirmation mismatch")
        reject("unfinished-result", "lot-confirm-report", "review", invalid,
               base / "clean", state["checkpoint"], *source, error="unfinished lot")
        capture("clean", state, {}, 0, pause="sample-2")
        capture("mixed", begin("mixed"), {"sample-2": 24, "sample-3": 18, "sample-4": 23}, 2)
        capture("watch", begin("watch"), {"sample-4": 22}, 0)
        capture("hold", begin("hold"), {"check-2": 24}, 1)
        capture("failed", begin("failed"), {}, 1, fault="sample-2")
        capture("stop", initial("stop", ["X", "A", "A"]), {"check-2": 24}, 1)
        reject("source-stop", "lot-confirm-plan", "alerts", *pairs("stop"), error="recover stopped")
        state = run("lot-continue", *approve("retry"), base / "retry", *pairs("stop"))
        capture("retry", state, {"sample-2": 24}, 2)
        capture("chain", begin("chain", "review", ("stop", "retry")), {}, 0)
        capture("quiet", initial("quiet", ["A"]), {"sample-1": 21.9}, 0)
        empty = run("lot-confirm-plan", "review", *pairs("quiet"))
        assert not empty["required"] and empty["order"] == [] and empty["planned_rounds"] == 0
        assert run("lot-confirm-plan", "alerts", *pairs("quiet"))["positions"] == 1
        reject("empty-work", "lot-confirm-start", "review", *approve("empty"),
               invalid, *pairs("quiet"), error="no matching positions")
        reject("nested", "lot-confirm-plan", "alerts", *pairs("mixed"), error="original screening")
        reject("missing-parent", "lot-confirm-plan", "review", *pairs("retry"), error="original stopped")
        reject("no-overwrite", "lot-confirm-start", "review", *approve("again"),
               base / "clean", *source, error="new output")

        trail = exercise_trails(base, run, begin, capture, pairs, approve, bench, pins, counts)

    # No peers remain; verify moved evidence with the original trusted pins.
    def args(name, mode, sources):
        return [mode, base / ("report-"+name), *pairs(name, *sources)]

    def report(name, status, outcomes, mode="alerts", sources=("source",)):
        params = args(name, mode, sources)
        r = run("lot-confirm-report", *params, code=status)
        out = params[1]
        assert r == read(out / "report.json") and r["status"] == status
        assert r["confirmation"]["checkpoint"] == pins[name]
        assert r["checkpoints"] == [pins[n] for n in sources]
        assert [row["outcome"] for row in r["rows"]] == outcomes
        with (out / "outcomes.csv").open(newline="") as stream:
            rows = list(csv.DictReader(stream))
        assert len(rows) == len(outcomes)
        for row, detail in zip(rows, r["rows"], strict=True):
            assert len(row) == 6 and all(detail[k] == v for k, v in row.items())
            assert ("margins" in detail["after"]) == (row["outcome"] != "UNRESOLVED")
        page = (out / "confirmation.html").read_text(encoding="utf8")
        assert all(x in page for x in [pins[name], r["binding"], *outcomes]) and "<script" not in page
        reports[name] = dict(status=status, mode=mode, sources=list(sources))
        cases.extend([name+"-"+s for s in ("json","ancestry","transitions","csv","html")])
        return r

    clean = report("clean", 0, ["PASS_AFTER_REVIEW"]*3, "review")
    assert clean["planned_rounds"] == counts["clean"] == 14
    mixed = report("mixed", 2, ["PASS_AFTER_REVIEW","REVIEW_AGAIN","WATCH_AFTER_REVIEW",
                               "NEW_REVIEW","WATCH_CLEARED"])
    assert counts["mixed"] == 22 and mixed["review_slots"] == ["sample-4","sample-1"]
    assert mixed["watch_slots"] == ["sample-5"]
    assert [r["original_slot"] for r in mixed["rows"]] == ["sample-3","sample-4","sample-5","sample-1","sample-2"]
    watch = report("watch", 0, ["PASS_AFTER_REVIEW"]*3+["WATCH_AGAIN","WATCH_CLEARED"])
    assert watch["watch_slots"] == ["sample-1"] and not watch["review_slots"]
    for n, finding in [("hold","HOLD"), ("failed","FAILED")]:
        partial = report(n, 1, ["PASS_AFTER_REVIEW"]+["UNRESOLVED"]*4)
        assert partial["rows"][1]["latest"] == finding
        assert partial["unresolved_slots"] == ["sample-4","sample-5","sample-1","sample-2"]
    remap = report("chain", 0, ["PASS_AFTER_REVIEW"], "review", ("stop","retry"))["rows"][0]
    assert remap["original_slot"] == "sample-3" and remap["confirmation_slot"] == "sample-1"
    assert remap["before"]["lot"] == 2 and remap["before"]["slot"] == "sample-2"
    cases.extend(["retained-first", "position-identity", "priority", "watch-pass", "stop-tail", "chain-remap"])
    shutil.move(base, root / "moved")
    base = root / "moved"
    for name, spec in reports.items():
        params = args(name, spec["mode"], spec["sources"])
        assert run("lot-confirm-verify", *params, code=spec["status"]) == read(params[1] / "report.json")
        cases.append(name+"-relocated")
    reject("wrong-mode","lot-confirm-report","review",invalid,*pairs("mixed","source"),error="does not match")
    reject("wrong-source","lot-confirm-report","alerts",invalid,*pairs("mixed","quiet"),error="does not match")
    reject("wrong-result","lot-confirm-verify","alerts",base/"report-mixed",
           *pairs("watch","source"),error="output mismatch")
    params = args("mixed","alerts",["source"])
    for file in ("report.json","confirmation.html","outcomes.csv"):
        f = params[1] / file
        original = f.read_bytes()
        f.write_bytes(original+b" ")
        reject("modified-"+file,"lot-confirm-verify",*params,error="output mismatch")
        f.write_bytes(original)
    # Change the reading, not just the slot. A reference and a 20 mV sample
    # can produce identical ZIPs when the capture timings also match.
    for name, slot, donor in [("source", "sample-3", "sample-4"),
                              ("mixed", "sample-1", "sample-2")]:
        f = base / name / slot / "round-1.zip"
        original = f.read_bytes()
        substitute = (base / name / donor / "round-1.zip").read_bytes()  # 24 mV
        assert substitute != original, (name, slot, donor)
        try:
            f.write_bytes(substitute)
            reject("substituted-"+name, "lot-confirm-verify", *params, error="chain or plan mismatch")
        finally:
            f.write_bytes(original)
    assert run("lot-confirm-verify", *params, code=2) == mixed
    assert len(set(cases)) == len(cases) and len(cases) >= 70
    replay_trails(base, run, pairs, trail)
    counts = {k:v for k,v in counts.items() if k not in trail["archives"]}
    write(root / "summary.json", dict(checkpoints=pins, reports=reports, cases=cases, archives=counts))
    print("PASS lot confirmation:",len(cases),"checks,",sum(counts.values()),"archives,",len(reports),"reports")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="moonscpi-confirm-") as temp:
        check_confirmation(Path(sys.argv[1]).resolve(), Path(temp)/"confirmation")
