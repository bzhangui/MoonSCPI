"""Independent simulated reference-board screening and offline report checks."""
from contextlib import ExitStack
from pathlib import Path
import csv
import hashlib
import json
import math
import shutil
import statistics
import subprocess
import sys
import tempfile

from series_checks import PLAN, RULES
from transport_checks import Bench, network, serial

SCREEN = PLAN.with_name("screen.json")


def check_screen(binary, root):
    root.mkdir(parents=True)
    bench = Bench()
    cases = []
    pins = {}
    pool = root / "pool"
    pool.mkdir()

    def run(*args, status=0, error=None):
        p = subprocess.run([str(binary), *map(str, args)], capture_output=True,
                           text=True, encoding="utf8", timeout=60)
        assert p.returncode == status, (args, p.returncode, p.stdout[:600], p.stderr)
        if error:
            assert error in p.stderr, (args, p.stderr)
            return
        return json.loads(p.stdout)

    def write(path, data):
        path.write_text(json.dumps(data), encoding="utf8")
        return path

    def take(slot, board, drops=None, *, ripple=3, status=0, interval=0, approved=None):
        rules = write(pool / (slot+".json"), dict(json.loads(RULES.read_bytes()), board=board, interval_ms=interval))
        values = iter(drops or [20]*5)

        def fetch():
            v = 5-next(values)/1000
            return (",".join([f"{v:.6f}"]*3)+"\r\n").encode()

        bench.override["meter", "FETC?"] = fetch
        bench.override["scope", ":WAV:DATA?"] = b"#14\x0a\x0b\x0a"+bytes([10+ripple])+b"\n"
        if status == 1:
            bench.override["meter", "RANG?"] = b"11\r\n"
        run("series-run", *(approved or (ready, pin)), rules, pool/slot, status=status)
        bench.override.clear()

    with ExitStack() as stack:
        roles = {r: stack.enter_context(serial(bench, r, "crlf") if r == "meter"
                                       else network(bench, r, r == "load")) for r in bench.ids}
        layout = write(pool/"layout.json", dict(format="moonscpi-bench-layout-v1", roles=roles))
        ready = pool/"ready.json"
        pin = run("bench-ready", PLAN, layout, ready)["sha256"]
        take("before", "REF-01")
        take("bad-start", "REF-01", [20, 20, 27, 20, 20], status=2)
        take("high-start", "REF-01", [24]*5)
        take("a", "DUT-A", [22]*5)
        take("b", "DUT-B", [16]*5)
        impulse = [20, 20, 24, 20, 20]
        take("c", "DUT-C", impulse)
        take("d", "DUT-D", ripple=4)
        take("b2", "DUT-B")
        take("bad-round", "DUT-E", [20, 20, 60, 20, 20], status=2)
        take("bad-config", "DUT-E", status=1)
        take("bad-delay", "DUT-E", interval=1)
        changed = pool/"other-ready.json"
        layout.write_bytes(layout.read_bytes()+b"\n")
        other = run("bench-ready", PLAN, layout, changed)["sha256"]
        take("other", "DUT-E", approved=(changed, other))
        take("shift", "REF-01", [22]*5)
        take("high-end", "REF-01", [24]*5)
        take("after", "REF-01")

    # Entire bench is offline. Copy only the selected complete series into each lot.
    def stage(name, samples, start="before", end="after", plan=None):
        dst = root/name
        dst.mkdir()
        boards = []
        for i, key in enumerate([start, *samples, end]):
            slot = "before" if i == 0 else "after" if i == len(samples)+1 else f"sample-{i}"
            shutil.copytree(pool/key, dst/slot)
            boards.append(json.loads((pool/key/"rules.json").read_bytes())["board"])
        return dst, write(dst/"plan.json", plan or dict(json.loads(SCREEN.read_bytes()), samples=boards[1:-1]))

    def index(dst, plan):
        result = run("screen-index", dst, plan, dst/"index.json")
        digest = hashlib.sha256((dst/"index.json").read_bytes()).hexdigest()
        assert digest == result["sha256"]
        pins[dst.name] = digest
        return [dst, dst/"index.json", digest, dst/"result"]

    def evaluate(name, samples, status=0, error=None, **opts):
        args = index(*stage(name, samples, **opts))
        report = run("screen-run", *args, status=status, error=error)
        cases.append(name)
        if error:
            assert not args[-1].exists()
            return
        assert report == run("screen-verify", *args, status=status)
        assert report["status"] == status
        with (args[-1]/"samples.csv").open(encoding="utf8", newline="") as f:
            rows = list(csv.DictReader(f))
        assert len(rows) == len(samples)*(1 if status == 1 else 2)
        assert all(None not in row and None not in row.values() for row in rows)
        if status == 1:
            assert all(x["decision"] == "HOLD" and not x["metrics"] for x in report["samples"])
            assert all(x["decision"] == "HOLD" and not x["mean_mv"] for x in rows)
            assert not report["review_boards"]
        return report, rows

    passed, _ = evaluate("pass", ["a", "b2"])
    assert passed["review_boards"] == []
    mixed, rows = evaluate("review", ["a", "b", "c", "d", "b2"], 2, plan=json.loads(SCREEN.read_bytes()))
    assert mixed["distinct_boards"] == 4 and mixed["review_boards"] == ["DUT-B", "DUT-C", "DUT-D"]
    samples = mixed["samples"]
    assert [x["decision"] for x in samples] == ["PASS", "REVIEW", "REVIEW", "REVIEW", "PASS"]
    assert samples[-1]["attempt"] == 2 and all(x["series_status"] == 0 for x in samples)
    assert math.isclose(float(rows[2]["mean_delta_mv"]), -4, abs_tol=1e-9)
    assert rows[2]["failed"] == "mean|peak"
    spike = samples[2]["metrics"][0]
    assert spike["failed"] == ["peak", "noise"] and spike["peak_round"] == 3
    assert math.isclose(spike["noise_increase_mv"], statistics.stdev(impulse), abs_tol=1e-9)
    assert math.isclose(spike["mean_mv"], statistics.mean(impulse), abs_tol=1e-9)
    assert math.isclose(samples[3]["metrics"][1]["mean_delta_mv"], 10, abs_tol=1e-9)
    cases.extend(["inclusive-threshold", "signed-offset", "impulse-round", "noise", "ripple", "retain-first-fail"])
    assert evaluate("drift", ["a"], 1, end="shift")[0]["checks"][0]["shifted"]
    bias = evaluate("biased", ["a"], 1, start="high-start", end="high-end")[0]["checks"][0]
    assert bias["before_outside"] and bias["after_outside"] and not bias["shifted"]
    assert evaluate("reference-fail", ["a"], 1, start="bad-start")[0]["before_status"] == 2
    loose = json.loads(SCREEN.read_bytes())
    loose["samples"] = ["DUT-E"]
    loose["limits"]["drop"].update(max_mean_delta_mv=100, max_peak_delta_mv=100, max_noise_increase_mv=100)
    failed = evaluate("preserve-round", ["bad-round"], 2, plan=loose)[0]["samples"][0]
    assert failed["failed_rounds"] == [3] and not failed["metrics"][0]["failed"]
    for slot, reason in [("bad-config", "blocked"), ("bad-delay", "conditions"), ("other", "readiness")]:
        evaluate(slot, [slot], 1, reason)
    evaluate("reversed", ["b", "a"], 1, "order")
    dst, path = stage("invalid", ["a"])
    original = json.loads(path.read_bytes())
    for name, changes, reason in [
        ("zero", dict(samples=[]), "count"), ("excess", dict(samples=["B"]*33), "count"),
        ("self", dict(samples=["REF-01"]), "differ"), ("wrong-board", dict(samples=["X"]), "wrong board"),
        ("unsafe", dict(samples=["=1+2"]), "identifier"), ("unknown", dict(extra=True), "requires fields"),
        ("negative", dict(limits={"drop": dict(original["limits"]["drop"], max_bias_mv=-1)}), "negative")]:
        run("screen-index", dst, write(path, dict(original, **changes)), dst/"invalid.json", status=1, error=reason)
        cases.append(name)
    bad = dict(original, limits={"drop": original["limits"]["drop"]})
    evaluate("missing-metric", ["a"], 1, "metrics", plan=bad)
    same, path = stage("reused", ["a"], end="before")
    run("screen-index", same, path, same/"index.json", status=1, error="reused")
    cases.append("reused")
    moved = root/"relocated"
    shutil.copytree(root/"review", moved)
    args = [moved, moved/"index.json", pins["review"], moved/"result"]
    assert run("screen-verify", *args, status=2) == mixed
    run("screen-run", *args, status=1, error="new output")
    cases.extend(["relocated", "no-overwrite"])
    for file, reason in [("index.json", "index SHA"), ("sample-1/report.json", "series SHA"),
                         ("result/report.json", "output mismatch"), ("result/samples.csv", "output mismatch"),
                         ("sample-2/round-3.zip", None)]:
        path = moved/file
        saved = path.read_bytes()
        path.write_bytes(saved+b" " if reason else saved[:10])
        if reason:
            run("screen-verify", *args, status=1, error=reason)
        else:
            p = subprocess.run([str(binary), "screen-verify", *map(str, args)], capture_output=True, timeout=30)
            assert p.returncode == 1 and p.stderr and not p.stdout
        path.write_bytes(saved)
        cases.append("tamper-"+file)
    assert run("screen-verify", *args, status=2) == mixed
    write(root/"summary.json", dict(cases=cases, pins=pins, acquisitions=len(list(pool.glob("*/report.json")))))
    print("PASS screen:", len(cases), "checks, reference hold, board diagnosis, retest and offline replay")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        check_screen(Path(sys.argv[1]).resolve(), Path(folder)/"screen")
