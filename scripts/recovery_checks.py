"""Independent stopped-lot fixtures. Every recovery command must work offline."""
from contextlib import ExitStack
import csv
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from lot_checks import digest, read, write
from series_checks import PLAN, RULES
from transport_checks import Bench, network, serial

SCHEDULE = PLAN.with_name("recovery-lot.json")


def check_recovery(binary, root):
    root.mkdir(parents=True)
    bench = Bench()
    cases, pins, counts = [], {}, {}
    bad = "f" * 64

    def run(*args, code=0, error=None):
        before = len(bench.commands)
        p = subprocess.run([str(binary), *map(str, args)], capture_output=True,
                           text=True, encoding="utf8", timeout=60)
        assert p.returncode == code, (args, p.returncode, p.stdout[:320], p.stderr[:250])
        if args[0] not in ("lot-step", "bench-ready") or error:
            assert len(bench.commands) == before, ("unexpected wire traffic", args)
        if error:
            assert error in p.stderr and not p.stdout, (args, p.stderr)
            return
        assert not p.stderr, (args, p.stderr)
        return json.loads(p.stdout)

    def reject(label, *args, error):
        run(*args, code=1, error=error)
        cases.append(label)

    def edit(label, f, *args, error):
        original = f.read_bytes()
        f.write_bytes(original + b" ")
        try:
            reject(label, *args, error=error)
        finally:
            f.write_bytes(original)

    def step(folder, state, drop=20, code=0, pause=False, fail=False):
        slot = state["next"]
        value = f"{5 - drop / 1000:.6f}"
        bench.override["meter", "FETC?"] = (",".join([value] * 3) + "\r\n").encode()
        if fail:
            bench.override["supply", "OUTP?"] = b"0\n"
        try:
            return run("lot-step", folder, state["checkpoint"], "--confirm", slot["slot"],
                       slot["board"], *(["--rounds", "1"] if pause else []), code=code)
        finally:
            bench.override.clear()

    def triage(folder, state, expected):
        name, pin = folder.name, state["checkpoint"]
        pins[name] = pin
        counts[name] = state["archived_rounds"]
        output = root / (name + "-list")
        report = run("lot-triage", folder, pin, output)
        assert report == run("lot-triage-verify", folder, pin, output)
        assert report["source"]["progress"] == state and report["status"] == 1
        assert [r["original"] for r in report["rows"]] == expected
        assert report["kept_samples"] == expected.count("PASS")
        assert report["recovery_samples"] == len(expected) - expected.count("PASS")
        assert report["recovery_rounds"] == (report["recovery_samples"] * 2 + 1) * 2
        assert report["pending_slots"] == [f"sample-{i}" for i, v in enumerate(expected, 1) if v != "PASS"]
        assert report["recovery"] is None
        cases.append(name + "-triage")
        return report

    invalid = root / "invalid"
    with ExitStack() as stack:
        roles = {r: stack.enter_context(serial(bench, r, "crlf") if r == "meter"
                                       else network(bench, r, r == "load")) for r in bench.ids}
        layout = write(root / "layout.json", dict(format="moonscpi-bench-layout-v1", roles=roles))
        ready = root / "approved.json"
        pin = run("bench-ready", PLAN, layout, ready)["sha256"]
        rules = write(root / "rules.json", dict(read(RULES), rounds=2))
        init = ["lot-init", ready, pin, SCHEDULE, digest(SCHEDULE), rules, digest(rules)]
        original = root / "source"
        state = run(*init, original)
        reject("not-started", "lot-triage", original, state["checkpoint"], invalid, error="unfinished lot")
        state = step(original, state, pause=True, code=3)
        reject("paused", "lot-recover", original, state["checkpoint"], ready, pin, invalid, error="unfinished lot")
        for slot, drop in [("before", 20), ("sample-1", 20), ("sample-2", 16), ("check-2", 20),
                           ("sample-3", 20), ("sample-4", 20), ("check-4", 22)]:
            assert state["next"]["slot"] == slot
            state = step(original, state, drop, code=1 if slot == "check-4" else 0)
        assert state["action"] == "STOP" and state["archived_rounds"] == 14
        expected = ["PASS", "REVIEW", "HOLD", "HOLD", "UNTESTED", "UNTESTED"]
        report = triage(original, state, expected)
        assert report["source"]["stopped_at"] == "check-4"
        assert [r["action"] for r in report["rows"]] == ["KEEP", "RECHECK", "RECHECK", "RECHECK", "COLLECT", "COLLECT"]
        assert [r["recovery_slot"] for r in report["rows"]] == [None] + [f"sample-{i}" for i in range(1, 6)]
        cases.extend(["held-checkpoint", "position-actions", "position-numbering"])
        source = [original, state["checkpoint"]]
        reject("stale-source", "lot-triage", original, bad, invalid, error="stale lot")
        reject("existing-list", "lot-triage", *source, root / "source-list", error="new output")
        reject("bad-ready", "lot-recover", *source, ready, bad, invalid, error="input SHA")
        bench.override["meter", "RANG?"] = b"11\r\n"
        changed = root / "changed.json"
        drift = run("bench-ready", PLAN, layout, changed)["sha256"]
        reject("range-drift", "lot-recover", *source, changed, drift, invalid, error="readiness drift")
        bench.override.clear()
        layout.write_bytes(layout.read_bytes() + b" ")
        different = root / "different.json"
        moved = run("bench-ready", PLAN, layout, different)["sha256"]
        reject("layout-drift", "lot-recover", *source, different, moved, invalid, error="layout changed")
        layout.write_bytes(layout.read_bytes()[:-1])
        fresh = root / "fresh.json"
        bench.override["meter", "RANG?"] = b"1.0E1\r\n"
        renewed = run("bench-ready", PLAN, layout, fresh)["sha256"]
        bench.override.clear()
        recover = ["lot-recover", *source, fresh, renewed]
        edit("template-edited", original / "template.json", *recover, invalid, error="stale lot")
        edit("report-edited", original / "before/report.json", *recover, invalid, error="report mismatch")
        edit("plan-edited", original / "plan.json", *recover, invalid, error="stale lot")

        for name in ("clear", "review", "stop", "blocked"):
            folder = root / name
            sheet = root / "source-list/positions.csv"
            saved = sheet.read_bytes()
            sheet.write_bytes(b"KEEP,all\n")
            current = run(*recover, folder)
            sheet.write_bytes(saved)
            plan = folder / "plan.json"
            assert read(plan)["samples"] == ["DUT-B", "DUT-A", "DUT-C", "DUT-D", "DUT-A"]
            assert read(plan)["every"] == 1 and read(plan)["recovery_of"] == source[1]
            assert current["planned_rounds"] == report["recovery_rounds"] == 22
            assert (folder / "template.json").read_bytes() == rules.read_bytes()
            if name == "clear":
                cases.extend(["ignore-edited-list", "repeat-label", "inherit-limits", "equivalent-settings"])
                reject("no-overwrite", *recover, folder, error="new output")
                reject("plan-bypass", *init[:3], plan, digest(plan), *init[5:], invalid, error="use lot-retest")
                reject("no-partial-merge", "lot-merge", *source, folder, current["checkpoint"], invalid,
                       error="unfinished lot")
                reject("wrong-first-board", "lot-step", folder, current["checkpoint"], "--confirm",
                       "before", "DUT-B", error="confirmation mismatch")
            while current["next"]:
                slot = current["next"]["slot"]
                if name == "clear" and slot == "sample-2":
                    current = step(folder, current, pause=True, code=3)
                    assert current["next_round"] == 2 and current["next"]["board"] == "DUT-A"
                    cases.append("recovery-resume")
                fail = name == "blocked" and slot == "sample-2"
                held = name == "stop" and slot == "check-2"
                review = name == "review" and slot == "sample-2"
                verdict = 1 if held or fail else 2 if name == "review" and slot == "after" else 0
                current = step(folder, current, 22 if held else 16 if review else 20, verdict, fail=fail)
            pins[name] = current["checkpoint"]
            counts[name] = current["archived_rounds"]
            if name in ("blocked", "stop"):
                reject("no-nested-" + name, "lot-recover", folder, pins[name], fresh, renewed, invalid,
                       error="original stopped lot")
            else:
                reject("not-stopped-" + name, "lot-triage", folder, pins[name], invalid, error="requires STOP")

        # Fail a measurement and a closing reference separately. Existing open
        # samples must never be mistaken for a closed section in either case.
        for name, failure, states in [
            ("opening", "before", ["UNTESTED"] * 6),
            ("failed", "sample-4", ["PASS", "PASS", "PENDING", "FAILED", "UNTESTED", "UNTESTED"]),
            ("pending", "check-2", ["PENDING", "PENDING"] + ["UNTESTED"] * 4),
            ("closing", "after", ["PASS"] * 4 + ["HOLD", "HOLD"]),
        ]:
            folder = root / name
            current = run(*init, folder)
            while current["next"]["slot"] != failure:
                current = step(folder, current)
            current = step(folder, current, drop=24, code=1, fail=name in ("failed", "pending"))
            item = triage(folder, current, states)
            assert item["source"]["stopped_at"] == failure
            assert item["source"]["progress"]["action"] == "STOP"
            cases.append(name + "-diagnosis")
        # A full recovery of a lot stopped before any successful sample.
        no_start = root / "opening"
        state = run("lot-recover", no_start, pins["opening"], fresh, renewed, root / "restart")
        assert state["planned_slots"] == 13 and state["next"]["slot"] == "before"
        cases.append("restart-all")
        # A failed acquisition requires a new run of the pending sample as well.
        failed = root / "failed"
        new = root / "repaired"
        state = run("lot-recover", failed, pins["failed"], fresh, renewed, new)
        assert read(new / "plan.json")["samples"] == ["DUT-A", "DUT-C", "DUT-D", "DUT-A"]
        while state["next"]:
            state = step(new, state)
        pins["repaired"] = state["checkpoint"]
        counts["repaired"] = state["archived_rounds"]
        cases.append("recapture-open-and-failed")
        assert not invalid.exists()

    # Recompute in the absence of all peers. Relocate first to catch path dependencies.
    portable = root / "moved"
    portable.mkdir()
    for name in [*pins, "source-list"]:
        shutil.move(root / name, portable / name)
    source = [portable / "source", pins["source"]]
    verify_list = ["lot-triage-verify", *source, portable / "source-list"]
    assert run(*verify_list) == report
    cases.append("relocated-list")
    for f in ("positions.csv", "report.json"):
        edit("list-" + f, portable / "source-list" / f, *verify_list, error="output mismatch")
    for old, name, code, pending in [
        ("source", "clear", 0, []),
        ("source", "review", 2, ["sample-3"]),
        ("source", "stop", 1, [f"sample-{i}" for i in range(3, 7)]),
        ("source", "blocked", 1, [f"sample-{i}" for i in range(3, 7)]),
        ("failed", "repaired", 0, []),
    ]:
        output = portable / (name + "-merge")
        args = [portable / old, pins[old], portable / name, pins[name], output]
        merged = run("lot-merge", *args, code=code)
        verify = ["lot-merge-verify", *args]
        assert merged == run(*verify, code=code) == read(output / "report.json")
        assert merged["status"] == code and merged["pending_slots"] == pending
        assert merged["source"]["progress"]["checkpoint"] == pins[old]
        assert merged["recovery"]["progress"]["checkpoint"] == pins[name]
        rows = merged["rows"]
        assert [r["board"] for r in rows] == read(SCHEDULE)["samples"]
        assert rows[0]["latest"] is None and rows[0]["decision"] == "PASS"
        if name == "review":
            assert [r["decision"] for r in rows] == ["PASS", "PASS", "REVIEW", "PASS", "PASS", "PASS"]
        if name in ("stop", "blocked"):
            assert rows[2]["latest"] == ("HOLD" if name == "stop" else "FAILED")
            assert all(r["decision"] == "HOLD" for r in rows[2:])
        if name == "repaired":
            assert rows[3]["original"] == "FAILED" and rows[3]["decision"] == "PASS"
        with (output / "positions.csv").open(newline="") as stream:
            csv_rows = list(csv.DictReader(stream))
            assert csv_rows == [{k: v or "" for k, v in row.items()} for row in rows]
        cases.extend([name + "-merged", name + "-csv", name + "-offline"])
        if name == "clear":
            assert [r["original"] for r in rows] == expected
            assert rows[2]["recovery_slot"] == "sample-2" and rows[5]["recovery_slot"] == "sample-5"
            reject("existing-merge", "lot-merge", *args, error="new output")
            reject("wrong-source", "lot-merge", portable / "failed", pins["failed"], *args[2:4],
                   invalid, error="does not match")
            reject("wrong-recovery-pin", "lot-merge", *args[:3], bad, invalid, error="stale lot")
            reject("wrong-source-pin", "lot-merge", args[0], bad, *args[2:4], invalid, error="stale lot")
            for f in ("positions.csv", "report.json"):
                edit("merged-" + f, output / f, *verify, error="output mismatch")
            edit("changed-child-plan", args[2] / "plan.json", *verify, error="stale lot")
            edit("changed-child-session", args[2] / "before/session-1.json", *verify, error="session mismatch")
            for side, path in [("old", args[0]), ("new", args[2])]:
                z = path / "sample-1/round-1.zip"
                backup = z.read_bytes()
                z.write_bytes((path / "sample-1/round-2.zip").read_bytes())
                try:
                    reject("substituted-" + side, *verify, error="chain or plan mismatch")
                finally:
                    z.write_bytes(backup)
            assert run(*verify) == merged
    assert not invalid.exists() and len(cases) == len(set(cases))
    write(root / "summary.json", dict(cases=cases, checkpoints=pins, archives=counts,
                                      total_archives=sum(counts.values())))
    print("PASS recovery lot:", len(cases), "checks,", sum(counts.values()), "archives, portable stop and recovery records")

if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="moonscpi-recovery-") as temp:
        check_recovery(Path(sys.argv[1]).resolve(), Path(temp) / "lot-recovery")
