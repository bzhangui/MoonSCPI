"""Independent repeatability oracle and mixed-transport bench scenarios."""
from contextlib import ExitStack
from pathlib import Path
import hashlib
import json
import math
import shutil
import statistics
import subprocess
import sys
import tempfile

from readiness_checks import PLAN
from transport_checks import Bench, network, serial

RULES = PLAN.with_name("series.json")


def check_series(binary, root):
    root.mkdir(parents=True)
    checks = []
    bench = Bench()
    pins = {}

    def run(*args, status=0, reject=None):
        p = subprocess.run([str(binary), *map(str, args)], text=True, encoding="utf8",
                           capture_output=True, timeout=30)
        assert p.returncode == status, (args, p.returncode, p.stdout[:800], p.stderr)
        if reject:
            assert reject in p.stderr, p.stderr
            return
        return json.loads(p.stdout)

    def rule(name, **changes):
        data = json.loads(RULES.read_bytes())
        data.update(changes)
        file = root / (name + ".json")
        file.write_text(json.dumps(data))
        return file

    def collect(name, drops, status=0, ripple=None):
        voltages = iter(drops)

        def fetch():
            v = 5 - next(voltages)/1000
            return (",".join([f"{v:.6f}"]*3)+"\r\n").encode()

        bench.override["meter", "FETC?"] = fetch
        if ripple:
            samples = iter(ripple)
            bench.override["scope", ":WAV:DATA?"] = lambda: b"#14\x0a\x0b\x0a" + bytes([10+next(samples)]) + b"\n"
        bench.commands.clear()
        output = root / name
        result = run("series-run", ready, pin, RULES, output, status=status)
        digest = hashlib.sha256((output / "report.json").read_bytes()).hexdigest()
        assert result["sha256"] == digest
        pins[name] = digest
        report = result["report"]
        assert report["status"] == status and report["board"] == "RailBoard-001"
        assert len(report["rounds"]) == report["attempted"]
        if status != 1:
            assert bench.commands.count(("meter", "FETC?")) == 5
            assert all(bench.commands.count((r, "*IDN?")) == 5 for r in bench.ids)
            for row in report["metrics"]:
                expected = drops if row["metric"] == "drop" else [10*x for x in ripple] if ripple else [30]*5
                for key, value in dict(mean_mv=statistics.mean(expected), stddev_mv=statistics.stdev(expected),
                                       span_mv=max(expected)-min(expected), drift_mv=expected[-1]-expected[0],
                                       min_round=expected.index(min(expected))+1, max_round=expected.index(max(expected))+1).items():
                    assert math.isclose(row[key], value, abs_tol=1e-9), (name, key, row, value)
        checks.append(name)
        bench.override.clear()
        return report

    with ExitStack() as stack:
        bindings = {r: stack.enter_context(serial(bench, r, "crlf") if r == "meter"
                                          else network(bench, r, r == "load")) for r in bench.ids}
        layout = root / "layout.json"
        layout.write_text(json.dumps(dict(format="moonscpi-bench-layout-v1", roles=bindings)))
        ready = root / "approved.json"
        pin = run("bench-ready", PLAN, layout, ready)["sha256"]
        bench.commands.clear()
        for key, changes in [("too-few", dict(rounds=1)), ("too-many", dict(rounds=129)),
                             ("fraction", dict(rounds=2.5)), ("negative-delay", dict(interval_ms=-1)),
                             ("no-limits", dict(limits={})), ("bad-board", dict(board="../test"))]:
            run("series-run", ready, pin, rule(key, **changes), root/"invalid", status=1, reject="invalid series")
            checks.append(key)
        run("series-run", ready, "f"*64, RULES, root/"invalid", status=1, reject="SHA-256")
        assert not bench.commands and not (root/"invalid").exists()
        checks.append("bad-pin")
        flat = [20]*5
        collect("stable", flat)
        collect("boundary", [20, 21, 22, 22, 23])
        drift = collect("drift", [20,21,22,23,24], 2)
        assert drift["metrics"][0]["failed"] == ["drift"] and not drift["failed_rounds"]
        collect("downward", [24,23,22,21,20], 2)
        span = collect("spike", [20,20,27,20,20], 2)
        assert set(span["metrics"][0]["failed"]) == {"span","stddev"}
        collect("ripple", flat, 2, [3,3,4,3,3])
        outlier = collect("limit", [20,20,60,20,20], 2)
        assert outlier["failed_rounds"] == [3]
        for name, role, query, outputs in [
                ("range-swap","meter","RANG?",[b"10\r\n",b"11\r\n"]),
                ("disconnect","load","FUNC?",[b"CC\n",None]),
                ("identity","scope","*IDN?",[(bench.ids["scope"]+"\n").encode(), b"OTHER,A,B,C\n"])]:
            replies = iter(outputs)
            bench.override[role, query] = lambda: next(replies)
            result = collect(name, flat, 1)
            assert result["metrics"] is None and result["attempted"] == 2
            assert result["failed_rounds"] == [2] and role in result["rounds"][1]["errors"]
            assert bench.commands.count(("meter","FETC?")) == 1
        bench.commands.clear()
        run("series-run", ready, pin, RULES, root/"stable", status=1, reject="new output")
        assert not bench.commands
        checks.append("no-overwrite")

    # No live instruments from this point on.
    for name, digest in pins.items():
        report = json.loads((root/name/"report.json").read_bytes())
        assert run("series-verify", root/name, digest, status=report["status"])["report"] == report
    moved = root/"offline"
    shutil.copytree(root/"drift", moved)
    run("series-verify", moved, pins["drift"], status=2)
    checks.append("relocated")
    loose = rule("loose", limits={m:dict(max_span_mv=100, max_abs_drift_mv=100, max_stddev_mv=100)
                                  for m in ["drop","ripple"]})
    assert run("series-rejudge", moved, pins["drift"], loose)["rejudged"]["status"] == 0
    assert run("series-rejudge", root/"limit", pins["limit"], loose, status=2)["rejudged"]["failed_rounds"] == [3]
    run("series-rejudge", root/"identity", pins["identity"], loose, status=1, reject="incomplete")
    run("series-rejudge", moved, pins["drift"], rule("other", board="Board-B"), status=1, reject="only series")
    checks.extend(["relaxed", "preserve-limit", "reject-incomplete", "reject-board-change"])
    assert hashlib.sha256((moved/"report.json").read_bytes()).hexdigest() == pins["drift"]
    for file, replacement, reason in [("round-2.zip", "round-3.zip", "chain"),
                                      ("rules.json", "../loose.json", "recomputed"),
                                      ("report.json", "../stable/report.json", "SHA-256")]:
        saved = (moved/file).read_bytes()
        shutil.copyfile(moved/replacement, moved/file)
        run("series-verify", moved, pins["drift"], status=1, reject=reason)
        (moved/file).write_bytes(saved)
        checks.append("tamper-"+file)
    (root/"summary.json").write_text(json.dumps(dict(cases=checks,pins=pins), indent=2))
    print("PASS series:", len(checks), "scenarios, sample statistics, stop, rejudge and portable evidence")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        check_series(Path(sys.argv[1]).resolve(), Path(folder)/"series")
