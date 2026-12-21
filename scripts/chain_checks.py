"""Repeated STOPs with independent TCP, serial and VISA peers, then offline replay."""
from contextlib import ExitStack
import csv
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from lot_checks import digest, read, write
from recovery_checks import SCHEDULE
from series_checks import PLAN, RULES
from transport_checks import Bench, network, serial


def check_chain(binary, root):
    root.mkdir(parents=True)
    bench = Bench()
    pins, counts, reports, cases = {}, {}, {}, []
    invalid = root / "unexpected"

    def run(*args, code=0, error=None):
        start = len(bench.commands)
        p = subprocess.run([binary, *map(str, args)], capture_output=True,
                           text=True, encoding="utf8", timeout=60)
        assert p.returncode == code, (args, p.returncode, p.stdout[:200], p.stderr[:250])
        if error or args[0] not in ("lot-step", "bench-ready"):
            assert len(bench.commands) == start, ("unexpected queries", args)
        if error:
            assert not p.stdout and error in p.stderr, (args, p.stderr)
        else:
            assert not p.stderr, (args, p.stderr)
            return json.loads(p.stdout)

    def reject(label, *args, error):
        run(*args, code=1, error=error)
        assert not invalid.exists()
        cases.append(label)

    def pairs(names):
        return [v for name in names for v in (root / name, pins[name])]

    def export(names, output, code, passed, planned):
        out = root / output
        result = run("lot-chain", out, *pairs(names), code=code)
        assert result == read(out / "report.json")
        assert result["status"] == code and result["passed"] == passed
        assert result["archived_rounds"] == sum(counts[n] for n in names)
        assert result["next_rounds"] == planned
        assert [lot["progress"]["checkpoint"] for lot in result["lots"]] == [pins[n] for n in names]
        assert [r["board"] for r in result["rows"]] == read(SCHEDULE)["samples"]
        assert len(result["pending_slots"]) == 6 - passed
        with (out / "positions.csv").open(newline="") as f:
            rows = list(csv.DictReader(f))
        assert len(rows) == 6
        for i, (row, record) in enumerate(zip(rows, result["rows"]), 1):
            assert row["original_slot"] == record["original_slot"] == f"sample-{i}"
            assert row["decision"] == record["decision"] and row["board"] == record["board"]
            assert row["next_slot"] == (record["next_slot"] or "")
            assert int(row["last_lot"]) == len(record["history"])
        with (out / "next.csv").open(newline="") as f:
            order = list(csv.DictReader(f))
        assert len(order) * 2 == planned
        for step, item in zip(order, result["next_order"], strict=True):
            assert step == dict(item, rounds="2", original_slot=item["original_slot"] or "")
        html = (out / "handover.html").read_text(encoding="utf8")
        assert all(pins[n] in html for n in names) and result["action"] in html
        assert html.count("<tr>") == 7
        reports[output] = dict(lots=names, status=code)
        cases.extend([output + suffix for suffix in ("-json", "-positions", "-schedule", "-html")])
        return result

    def measure(name, state, fault="", review="", pause=""):
        folder = root / name
        while state["next"]:
            slot = state["next"]["slot"]
            failed = slot == fault and fault in ("sample-3", "check-2")
            v = "4.984" if slot == review else "4.976" if slot == fault else "4.980"
            bench.override["meter", "FETC?"] = (",".join([v] * 3) + "\r\n").encode()

            def step(*flags, code=0):
                return run("lot-step", folder, state["checkpoint"], "--confirm", slot,
                           state["next"]["board"], *flags, code=code)

            if pause == slot:
                state = step("--rounds", 1, code=3)
                assert state["next_round"] == 2
                cases.append(name + "-resume")
            if failed:
                bench.override["supply", "OUTP?"] = b"0\n"
            state = step(code=1 if fault == slot else 2 if review and slot == "after" else 0)
            bench.override.clear()
        assert state["action"] == ("STOP" if fault else "FINISH")
        pins[name] = state["checkpoint"]
        counts[name] = state["archived_rounds"]

    with ExitStack() as stack:
        roles = {r: stack.enter_context(serial(bench, r, "crlf") if r == "meter"
                                        else network(bench, r, r == "load")) for r in bench.ids}
        layout = write(root / "layout.json", dict(format="moonscpi-bench-layout-v1", roles=roles))
        rules = write(root / "rules.json", dict(read(RULES), rounds=2))

        def precheck(label):
            ready = root / (label + ".json")
            return ready, run("bench-ready", PLAN, layout, ready)["sha256"]

        def start(name, names, plan):
            state = run("lot-continue", *precheck(name), root / name, *pairs(names))
            assert state["planned_rounds"] == plan["next_rounds"]
            assert read(root / name / "plan.json")["recovery_of"] == pins[names[-1]]
            assert [i["board"] for i in plan["next_order"] if i["original_slot"]] == read(
                root / name / "plan.json")["samples"]
            return state

        ready = precheck("first")
        initial = run("lot-init", *ready, SCHEDULE, digest(SCHEDULE), rules, digest(rules), root / "original")
        measure("original", initial, fault="check-4", review="sample-2")
        a = ["original"]
        one = export(a, "first-stop", 1, 1, 22)
        measure("retry1", start("retry1", a, one), fault="check-2", pause="check-2")
        b = a + ["retry1"]
        two = export(b, "second-stop", 1, 2, 18)
        assert two["rows"][2]["history"][-1]["finding"] == "PENDING"
        assert two["pending_slots"] == [f"sample-{n}" for n in range(3, 7)]
        assert [i["original_slot"] for i in two["next_order"]][1::2] == two["pending_slots"]
        assert two["action"] == "RECHECK_BENCH"
        cases.extend(["unclosed-reference", "carry-forward", "map-repeated-boards"])
        bench.override["meter", "RANG?"] = b"11\r\n"
        changed = precheck("drift")
        bench.override.clear()
        reject("changed-range", "lot-continue", *changed, invalid, *pairs(b), error="readiness drift")
        reject("wrong-approval", "lot-continue", ready[0], "a"*64, invalid, *pairs(b), error="input SHA")
        sheet = root / "second-stop/next.csv"
        saved = sheet.read_bytes()
        sheet.write_bytes(b"PASS,all\n")
        state = start("retry2", b, two)
        sheet.write_bytes(saved)
        cases.append("ignore-edited-schedule")
        reject("partial-lot", "lot-chain", invalid, *pairs(b), root / "retry2", state["checkpoint"],
               error="unfinished lot")
        measure("retry2", state, fault="sample-3")
        c = b + ["retry2"]
        three = export(c, "third-stop", 1, 4, 10)
        assert three["pending_slots"] == ["sample-5", "sample-6"]
        assert [x["slot"] for x in three["next_order"]] == ["before", "sample-1", "check-1", "sample-2", "after"]
        assert [x["board"] for x in three["next_order"]] == ["REF-01", "DUT-D", "REF-01", "DUT-A", "REF-01"]
        assert three["rows"][4]["history"][-1]["finding"] == "FAILED"
        cases.extend(["failure-localized", "exact-reference-order"])
        measure("clear", start("clear", c, three), pause="sample-2")
        done = export(c + ["clear"], "complete", 0, 6, 0)
        assert counts == dict(original=14, retry1=10, retry2=11, clear=10), counts
        assert done["archived_rounds"] == 45 and done["action"] == "PASS", done["action"]
        assert [x["slot"] for x in done["rows"][5]["history"]] == ["sample-6","sample-5","sample-4","sample-2"]
        assert [x["finding"] for x in done["rows"][1]["history"]] == ["REVIEW","PASS"]
        cases.extend(["retired-once", "repeated-id-mapped", "all-clear"])
        measure("suspect", start("suspect", c, three), review="sample-2")
        review = export(c + ["suspect"], "review", 2, 5, 0)
        assert review["pending_slots"] == ["sample-6"] and review["action"] == "REVIEW"
        reject("no-cherry-picking", "lot-continue", *ready, invalid, *pairs(c + ["suspect"]),
               error="completed lot")
        reject("no-extra-attempt", "lot-chain", invalid, *pairs(c + ["clear","suspect"]),
               error="completed lot")
        limit = list(c)
        for i in range(3,9):
            name = "blocked" + str(i)
            measure(name, start(name, limit, three), fault="before")
            limit.append(name)
        end = export(limit, "limit", 1, 4, 0)
        assert end["action"] == "LIMIT" and end["pending_slots"] == ["sample-5", "sample-6"]
        reject("attempt-limit", "lot-continue", *ready, invalid, *pairs(limit), error="eight recoveries")
        reject("too-long", "lot-chain", invalid, *pairs(limit + ["clear"]), error="up to eight")

    # Every peer has exited. Move the entire tree to prove paths are not pinned.
    original = root
    root = original / "moved"
    root.mkdir()
    for name in [*pins, *reports]:
        shutil.move(original / name, root / name)
    for name, info in reports.items():
        verify = ["lot-chain-verify", root / name, *pairs(info["lots"])]
        assert run(*verify, code=info["status"]) == read(root / name / "report.json")
        cases.append(name + "-offline")

    good = pairs(c + ["clear"])
    reject("skipped-parent", "lot-chain", invalid, *pairs(["original","retry2"]), error="does not match")
    reject("missing-root", "lot-chain", invalid, *good[2:], error="original stopped")
    reject("duplicate", "lot-chain", invalid, *pairs(b+b), error="duplicate")
    reject("unpaired", "lot-chain", invalid, *good[:-1], error="up to eight")
    reject("stale", "lot-chain", invalid, *good[:-1], "e"*64, error="stale lot")
    reject("overwrite", "lot-chain", root / "complete", *good, error="new output")
    reject("other-branch", "lot-chain-verify", root / "complete", *pairs(c+["suspect"]), error="output mismatch")
    for name in ("report.json", "positions.csv", "next.csv", "handover.html"):
        file = root / "third-stop" / name
        saved = file.read_bytes()
        file.write_bytes(saved + b" ")
        reject("edited-" + name, "lot-chain-verify", file.parent, *pairs(c), error="output mismatch")
        file.write_bytes(saved)
    for name, reason in [("original/template.json","stale lot"), ("retry1/plan.json","stale lot"),
                         ("retry2/before/session-1.json","session mismatch"),
                         ("clear/sample-2/report.json","report mismatch")]:
        file = root / name
        saved = file.read_bytes()
        file.write_bytes(saved + b" ")
        reject("edited-" + name, "lot-chain-verify", root / "complete", *good, error=reason)
        file.write_bytes(saved)
    assert run("lot-chain-verify", root / "complete", *good) == done
    assert len(cases) == len(set(cases)) and len(cases) >= 55
    write(original / "summary.json", dict(cases=cases, checkpoints=pins, reports=reports, archives=counts,
                                           total_archives=sum(counts.values())))
    print("PASS lot chain:", len(cases), "checks,", sum(counts.values()), "archives, repeated stops and offline handover")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="moonscpi-chain-") as temp:
        check_chain(Path(sys.argv[1]).resolve(), Path(temp) / "chain")
