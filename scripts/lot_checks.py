"""Black-box guided lot tests on independent TCP, virtual serial and VISA peers."""
from contextlib import ExitStack
from pathlib import Path
import csv
import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
import threading

from series_checks import PLAN, RULES
from transport_checks import Bench, network, serial

PLAN_LOT = PLAN.with_name("lot.json")


def read(path):
    return json.loads(path.read_bytes())


def write(path, value):
    path.write_text(json.dumps(value), encoding="utf8")
    return path


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def check_lot(binary, root):
    root.mkdir(parents=True)
    bench = Bench()
    cases, checkpoints, indexes = [], {}, {}
    invalid_pin = "f" * 64

    def run(*args, code=0, error=None):
        p = subprocess.run([str(binary), *map(str, args)], capture_output=True,
                           text=True, encoding="utf8", timeout=60)
        assert p.returncode == code, (args, p.returncode, p.stdout[:400], p.stderr[:300])
        if error:
            assert error in p.stderr and not p.stdout, (args, p.stderr)
            return
        assert not p.stderr, (args, p.stderr)
        return json.loads(p.stdout)

    def reject(label, *args, error):
        count = len(bench.commands)
        run(*args, code=1, error=error)
        assert len(bench.commands) == count, (label, "unexpected instrument traffic")
        cases.append(label)

    def corrupt(label, path, *args, error):
        saved = path.read_bytes()
        path.write_bytes(saved + b" ")
        try:
            reject(label, *args, error=error)
        finally:
            path.write_bytes(saved)

    def command(folder, state):
        pos = state["next"]
        return ["lot-step", folder, state["checkpoint"], "--confirm", pos["slot"], pos["board"]]

    def move(folder, state, *, drop=20, code=0, flags=()):
        bench.override["meter", "FETC?"] = (",".join([f"{5 - drop / 1000:.6f}"] * 3) + "\r\n").encode()
        before = bench.commands.count(("meter", "FETC?"))
        after = run(*command(folder, state), *flags, code=code)
        count = bench.commands.count(("meter", "FETC?")) - before
        assert count == after["archived_rounds"] - state["archived_rounds"]
        assert after["remaining_rounds"] + after["archived_rounds"] == after["planned_rounds"]
        return after

    def finish(folder, state, code):
        pin = state["checkpoint"]
        target = root / (folder.name + "-results")
        report = run("lot-finish", folder, pin, target, code=code)
        assert report == run("lot-verify", folder, pin, target, code=code)
        index = target / "index.json"
        assert digest(index) == report["index_sha256"]
        assert report == run("screen-verify", folder, index, digest(index), target / "result", code=code)
        checkpoints[folder.name] = pin
        indexes[folder.name] = digest(index)
        return [folder, index, digest(index)]

    with ExitStack() as stack:
        roles = {r: stack.enter_context(serial(bench, r, "crlf") if r == "meter"
                                      else network(bench, r, r == "load")) for r in bench.ids}
        layout = write(root / "layout.json", dict(format="moonscpi-bench-layout-v1", roles=roles))
        ready = root / "approved.json"
        approved = run("bench-ready", PLAN, layout, ready)["sha256"]
        template = write(root / "rules.json", dict(read(RULES), rounds=2))
        init = ["lot-init", ready, approved, PLAN_LOT, digest(PLAN_LOT), template, digest(template)]
        work = root / "main"
        for i, name in [(2, "ready"), (4, "plan"), (6, "template")]:
            bad = init.copy()
            bad[i] = invalid_pin
            reject("wrong-" + name, *bad, work, error="input SHA")
        mismatch = read(PLAN_LOT)
        mismatch["limits"]["unknown"] = mismatch["limits"].pop("drop")
        bad_plan = write(root / "bad-metric.json", mismatch)
        reject("metric", *init[:3], bad_plan, digest(bad_plan), *init[5:], work, error="metrics mismatch")
        assert not work.exists()
        initial = run(*init, work)
        assert initial["planned_slots"] == 6 and initial["planned_rounds"] == 12
        assert initial["next"] == dict(board="REF-01", slot="before", role="reference")
        assert initial == run("lot-status", work, initial["checkpoint"])
        cases.append("offline-init")
        reject("no-overwrite", *init, work, error="new output")
        cmd = command(work, initial)
        reject("wrong-position", *cmd[:-2], "check-2", "REF-01", error="confirmation mismatch")
        reject("wrong-board", *cmd[:-1], "ref-01", error="confirmation mismatch")
        reject("wrong-checkpoint", *cmd[:2], invalid_pin, *cmd[3:], error="stale lot")
        reject("zero-rounds", *cmd, "--rounds", 0, error="rounds must")
        reject("bad-timeout", *cmd, "--timeout-ms", 60001, error="timeout must")
        reject("incomplete-export", "lot-finish", work, initial["checkpoint"], root / "invalid", error="incomplete lot")
        for f in ("ready.json", "template.json", "plan.json"):
            corrupt("changed-" + f, work / f, *cmd, error="stale lot")
        assert not (work / "before").exists()
        paused = move(work, initial, flags=("--rounds", 1), code=3)
        assert paused["action"] == "RESUME" and paused["next_round"] == 2
        cases.append("pause")
        reject("stale-retry", *cmd, error="stale lot")
        reject("early-swap", *command(work, paused)[:-2], "sample-1", "DUT-A", error="confirmation mismatch")
        corrupt("changed-slot-rules", work / "before/rules.json", *command(work, paused), error="session mismatch")
        (work / "before/PAUSE").touch()
        assert move(work, paused, code=3)["active"]["paused"]
        (work / "before/PAUSE").unlink()
        cases.append("pause-file")

        # Force an interruption while the instruments are waiting. Only one writer may own the lot.
        entered, release = threading.Event(), threading.Event()

        def stall():
            entered.set()
            release.wait(20)
            return None

        bench.override["supply", "MEAS:VOLT? (@1)"] = stall
        resume = command(work, paused)
        task = subprocess.Popen([str(binary), *map(str, resume), "--timeout-ms", "30000"],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            assert entered.wait(10), "second round did not start"
            # Other peers of the first process may still complete their requests.
            identities = bench.commands.count(("supply", "*IDN?"))
            run(*resume, code=1, error="workspace is busy")
            run("lot-status", work, code=1, error="workspace is busy")
            assert bench.commands.count(("supply", "*IDN?")) == identities and task.poll() is None
            cases.extend(["busy-writer", "busy-reader"])
        finally:
            task.kill()
            task.communicate(timeout=8)
            release.set()
            bench.override.clear()
        saved = run("lot-status", work)
        assert saved["active"]["session_rounds"] == [1, 0]
        assert saved["archived_rounds"] == 1
        cases.append("killed-in-flight")
        reject("pre-kill-checkpoint", *resume, error="stale lot")
        relocated = root / "temporary"
        work.rename(relocated)
        assert run("lot-status", relocated, saved["checkpoint"]) == saved
        relocated.rename(work)
        cases.append("move-and-resume")
        state = move(work, saved)
        assert read(work / "before/report.json")["session_rounds"] == [1, 0, 1]
        assert state["next"]["slot"] == "sample-1"
        cmd = command(work, state)
        corrupt("edited-report", work / "before/report.json", *cmd, error="report mismatch")
        (work / "sample-2").mkdir()
        reject("gap", *cmd, error="lot slot gap")
        (work / "sample-2").rmdir()
        (work / "sample-33").mkdir()
        reject("extra-slot", *cmd, error="unexpected screening slot")
        (work / "sample-33").rmdir()
        # Model a crash after the final ZIP but before the atomic report rename.
        report = work / "before/report.json"
        original = report.read_bytes()
        report.rename(work / "before/report.json.part")
        finalizing = run("lot-status", work)
        assert finalizing["action"] == "FINALIZE"
        count = len(bench.commands)
        assert move(work, finalizing) == state
        assert len(bench.commands) == count and report.read_bytes() == original
        cases.append("finalize-without-queries")

        # Original order A/B/A. First A fails, last A passes, B passes.
        for i, (position, drop) in enumerate([("sample-1", 16), ("sample-2", 20),
                                             ("check-2", 20), ("sample-3", 20), ("after", 20)]):
            assert state["next"]["slot"] == position
            state = move(work, state, drop=drop, code=2 if position == "after" else 0)
            if i < 4:
                assert state["screen_status"] is None
                assert state["pending_samples"] == [["sample-1"], ["sample-1", "sample-2"], [], ["sample-3"]][i]
            if i == 2:
                assert state["review_boards"] == ["DUT-A"]
                reject("repeat-position", *command(work, state)[:-2], "sample-1", "DUT-A",
                       error="confirmation mismatch")
        cases.extend(["pending-samples", "no-premature-pass"])
        assert state["action"] == "FINISH" and state["next"] is None
        assert state["review_boards"] == ["DUT-A"] and state["screen_status"] == 2
        cases.extend(["partial-tail", "prior-review-kept", "automatic-rules"])
        reject("completed", "lot-step", work, state["checkpoint"], "--confirm", "after", "REF-01",
               error="stopped or complete")
        source = finish(work, state, 2)
        reject("result-exists", "lot-finish", work, state["checkpoint"], source[1].parent, error="new output")
        assert read(source[1])["reports"] == {
            slot: digest(work / slot / "report.json")
            for slot in ("before", "sample-1", "sample-2", "check-2", "sample-3", "after")}
        cases.append("index-pins")
        repeat = root / "repeat"
        linked = ["lot-retest", *source, ready, approved, repeat]
        reject("untrusted-source", *linked[:3], invalid_pin, *linked[4:], error="index SHA")
        bench.override["meter", "RANG?"] = b"11\r\n"
        changed = root / "drift.json"
        drift_pin = run("bench-ready", PLAN, layout, changed)["sha256"]
        reject("changed-range", "lot-retest", *source, changed, drift_pin, repeat, error="readiness drift")
        bench.override.clear()
        fresh = root / "repeat-ready.json"
        fresh_pin = run("bench-ready", PLAN, layout, fresh)["sha256"]
        count = len(bench.commands)
        again = run("lot-retest", *source, fresh, fresh_pin, repeat)
        assert len(bench.commands) == count and again["planned_slots"] == 3
        assert read(repeat / "plan.json")["retest_of"] == source[2]
        assert read(repeat / "plan.json")["samples"] == ["DUT-A"]
        cases.append("linked-retest")
        reject("linked-plan-bypass", *init[:3], repeat / "plan.json", digest(repeat / "plan.json"),
               *init[5:], root / "invalid", error="use lot-retest")
        for _ in range(3):
            again = move(repeat, again)
        assert again["action"] == "FINISH" and again["screen_status"] == 0
        repeated = finish(repeat, again, 0)
        reject("nothing-left", "lot-retest", *repeated, fresh, fresh_pin, root / "invalid", error="no retest")
        verdict = run("retest-compare", *source, *repeated, root / "comparison")
        assert verdict["results"][0]["outcome"] == "PASS_AFTER_REVIEW" and not verdict["pending"]
        cases.extend(["clean-finish", "comparison"])
        for name, sequence, reason in [
            ("opening", [24], "OPENING_REFERENCE"),
            ("middle", [20, 20, 20, 22], "REFERENCE_HOLD"),
            ("closing", [20, 20, 20, 20, 20, 22], "REFERENCE_HOLD"),
        ]:
            folder = root / name
            held = run(*init, folder)
            for pos, value in enumerate(sequence):
                held = move(folder, held, drop=value, code=1 if pos + 1 == len(sequence) else 0)
            assert held["action"] == "STOP" and held["next"] is None and held["reason"] == reason
            assert held == run("lot-status", folder, held["checkpoint"], code=1)
            if name == "middle":
                assert held["hold_boards"] == ["DUT-A", "DUT-B"]
            reject(name + "-stop", "lot-step", folder, held["checkpoint"], "--confirm", "sample-3",
                   "DUT-A", error="stopped or complete")
            if name == "closing":
                finish(folder, held, 1)
                cases.append("final-hold-export")
            else:
                reject(name + "-no-export", "lot-finish", folder, held["checkpoint"],
                       root / "invalid", error="incomplete lot")
        blocked = root / "blocked"
        start = run(*init, blocked)
        bench.override["supply", "OUTP?"] = b"0\n"
        fault = run(*command(blocked, start), code=1)
        assert fault["action"] == "STOP" and fault["reason"] == "ACQUISITION_FAILED"
        assert fault["active"]["blocked"] and fault["archived_rounds"] == 1
        assert fault == run("lot-status", blocked, fault["checkpoint"], code=1)
        reject("configuration-stop", "lot-step", blocked, fault["checkpoint"],
               "--confirm", "before", "REF-01", error="stopped or complete")
        cases.append("blocked-evidence")
        (blocked / "before/report.json").rename(blocked / "before/report.json.part")
        interrupted = run("lot-status", blocked)
        assert interrupted["action"] == "FINALIZE" and interrupted["next_round"] is None
        count = len(bench.commands)
        assert move(blocked, interrupted, code=1) == fault and len(bench.commands) == count
        cases.append("blocked-finalize")
        bench.override.clear()
        assert not (root / "invalid").exists()

    # Offline verification should be independent of absolute paths and the live bench.
    portable = root / "moved"
    portable.mkdir()
    for name in ("main", "main-results", "repeat", "repeat-results", "comparison"):
        shutil.move(root / name, portable / name)
    args = []
    for name, code in [("main", 2), ("repeat", 0)]:
        folder = portable / name
        out = portable / (name + "-results")
        verify = ["lot-verify", folder, checkpoints[name], out]
        report = run(*verify, code=code)
        assert report["index_sha256"] == indexes[name]
        args.extend([folder, out / "index.json", indexes[name]])
        cases.append("relocated-" + name)
        if name == "main":
            corrupt("index-edit", out / "index.json", *verify, error="index mismatch")
            for f in ("report.json", "samples.csv", "retest.csv"):
                corrupt("result-" + f, out / "result" / f, *verify, error="screen output mismatch")
            with (out / "result/samples.csv").open(newline="") as f:
                assert {r["board"] for r in csv.DictReader(f)} == {"DUT-A", "DUT-B"}
            path = folder / "sample-1/round-1.zip"
            backup = path.read_bytes()
            path.write_bytes((folder / "sample-2/round-1.zip").read_bytes())
            try:
                reject("round-substitution", *verify, error="chain or plan mismatch at round 2")
            finally:
                path.write_bytes(backup)
    assert verdict == run("retest-verify", *args, portable / "comparison")
    cases.append("offline-comparison")
    assert len(set(cases)) == len(cases)
    write(root / "summary.json", dict(cases=cases, checkpoints=checkpoints, indexes=indexes,
                                      primary_rounds=12, repeat_rounds=6))
    print("PASS lot:", len(cases), "checks, guided sampling, active stop, crash recovery and linked retest")

if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="moonscpi-lot-") as temp:
        check_lot(Path(sys.argv[1]).resolve(), Path(temp) / "lot")
