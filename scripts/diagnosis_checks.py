"""Black-box lot diagnostics with independent numeric and evidence checks."""
from contextlib import ExitStack
import csv
import json
import math
from pathlib import Path
import shutil
import statistics
import subprocess
import sys
import tempfile
import zipfile

from chain_checks import check_chain
from lot_checks import digest, read, write
from recovery_checks import SCHEDULE
from series_checks import PLAN, RULES
from transport_checks import Bench, network, serial


def check_diagnosis(binary, root, chain):
    root.mkdir(parents=True)
    bench = Bench()
    cases, pins, reports = [], {}, {}
    invalid = root / "unexpected"

    def run(*args, code=0, error=None):
        start = len(bench.commands)
        p = subprocess.run([binary, *map(str, args)], capture_output=True,
                           text=True, encoding="utf8", timeout=90)
        assert p.returncode == code, (args, p.returncode, p.stdout[:220], p.stderr[:350])
        if args[0].startswith("lot-diagnose"):
            assert len(bench.commands) == start
        if error:
            assert not p.stdout and error in p.stderr, (args, p.stderr)
        else:
            assert not p.stderr, (args, p.stderr)
            return json.loads(p.stdout)

    def reject(label, *args, error):
        run(*args, code=1, error=error)
        assert not invalid.exists()
        cases.append(label)

    with ExitStack() as stack:
        roles = {r: stack.enter_context(serial(bench, r, "crlf") if r == "meter"
                                        else network(bench, r, r == "load")) for r in bench.ids}
        layout = write(root / "layout.json", dict(format="moonscpi-bench-layout-v1", roles=roles))
        ready = root / "ready.json"
        approved = run("bench-ready", PLAN, layout, ready)["sha256"]

        def capture(name, samples, status, strict=False, ripple=False):
            plan = write(root / (name + "-plan.json"), dict(read(SCHEDULE),
                         samples=["DUT-" + str(i % 2) for i in range(len(samples))], every=len(samples)))
            rules = dict(read(RULES), rounds=2)
            if strict:
                rules["limits"]["drop"]["max_abs_drift_mv"] = 0.5
            template = write(root / (name + "-rules.json"), rules)
            folder = root / name
            state = run("lot-init", ready, approved, plan, digest(plan), template, digest(template), folder)
            if name == "mixed":
                reject("unfinished", "lot-diagnose", invalid, folder, state["checkpoint"], error="unfinished lot")
            for i, pair in enumerate([(20, 20), *samples, (20, 20)]):
                slot = state["next"]
                for j, mv in enumerate(pair):
                    val = f"{5 - mv/1000:.7f}"
                    bench.override["meter", "FETC?"] = (",".join([val]*3) + "\r\n").encode()
                    if ripple and i == 1:
                        bench.override["scope", ":WAV:DATA?"] = b"#14\x0a\x0b\x0c\x0e\n"
                    expected = 3 if j == 0 else status if slot["slot"] == "after" else 0
                    state = run("lot-step", folder, state["checkpoint"], "--confirm", slot["slot"],
                                slot["board"], "--rounds", 1, code=expected)
                    bench.override.clear()
            assert state["screen_status"] == status and state["action"] == "FINISH"
            pins[name] = state["checkpoint"]

        samples = [(21.8, 21.8), (18, 18), (22.4, 22.4), (17, 24), (19.3, 20.9), (20, 20)]
        capture("mixed", samples, 2)
        capture("watch", [(21.9, 21.9)], 0)
        capture("stable", [(20, 20)], 0)
        capture("series", [(19.5, 20.5)], 2, strict=True)
        capture("ripple", [(20, 20)], 2, ripple=True)

    # No peer is listening from here on. Reuse the same validated lots as lot-chain.
    prior = read(chain / "summary.json")

    def args_for(names):
        return [v for n in names for v in ((root / n, pins[n]) if n in pins else
                                            (chain / "moved" / n, prior["checkpoints"][n]))]

    def export(label, names, code):
        output = root / ("report-" + label)
        args = args_for(names)
        data = run("lot-diagnose", output, *args, code=code)
        assert data == read(output / "report.json")
        assert data["status"] == code and data["watch_percent"] == 90
        assert [lot["checkpoint"] for lot in data["lots"]] == args[1::2]
        assert data == run("lot-diagnose-verify", output, *args, code=code)
        with (output / "margins.csv").open(newline="") as stream:
            records = list(csv.DictReader(stream))
        assert records and all(len(row) == 16 and None not in row and None not in row.values() for row in records)
        html = (output / "diagnosis.html").read_text(encoding="utf8")
        assert all(pin in html for pin in args[1::2]) and "<script" not in html
        assert all(row["board"] in html for row in data["rows"])
        for record in records:
            if record["level"]:
                assert record["finding"] in ("PASS", "REVIEW")
            else:
                assert record["finding"] in ("HOLD", "PENDING", "FAILED", "UNTESTED")
                assert not record["delta_mv"] and not record["remaining_mv"]
            if record["rule"] == "peak":
                folder = args[2*(int(record["lot"])-1)]
                assert digest(folder / record["archive"]) == record["sha256"]
        reports[label] = dict(lots=names, status=code)
        cases.extend([label+s for s in ("-verdict", "-csv", "-html", "-replay")])
        return data

    def raw_drop(path):
        with zipfile.ZipFile(path) as archive:
            def readback(role, query):
                raw = json.loads(archive.read(f"roles/{role}.json"))
                responses = [x for x in raw["trace"]["exchanges"] if x["query"] == query]
                assert len(responses) == 1
                return bytes.fromhex(responses[0]["wire_hex"]).decode("ascii").strip()

            source = float(readback("supply", "MEAS:VOLT? (@1)"))
            volts = [float(x) for x in readback("meter", "FETC?").split(",")]
            assert len(volts) == 3 and len(set(volts)) == 1
            return (source - volts[0]) * 1000

    mixed = export("mixed", ["mixed"], 2)
    assert mixed["watch_slots"] == ["sample-1", "sample-2"]
    assert mixed["review_slots"] == ["sample-3", "sample-4", "sample-5"]
    assert not mixed["held_slots"]
    for i, (pair, row) in enumerate(zip(samples, mixed["rows"], strict=True), 1):
        measured = [raw_drop(root / "mixed" / f"sample-{i}" / f"round-{j}.zip") for j in (1, 2)]
        assert all(math.isclose(a, b, abs_tol=1e-8) for a, b in zip(measured, pair, strict=True))
        values = [v-20 for v in measured]
        expected = [statistics.mean(values), max(values, key=abs), statistics.stdev(measured)]
        history = row["history"][0]
        margins = [m for m in history["margins"] if m["metric"] == "drop"]
        for k, rule in enumerate(("mean", "peak", "noise")):
            observed = margins[k]
            bound = [2,3,1][k]
            load = abs(expected[k])
            assert observed["rule"] == rule and observed["limit_mv"] == bound
            assert math.isclose(observed["delta_mv"], expected[k], abs_tol=1e-8), (i,rule,observed,expected)
            assert math.isclose(observed["remaining_mv"], bound-load, abs_tol=1e-8)
            assert observed["level"] == ("OVER" if load > bound+1e-9 else
                                         "WATCH" if load >= 0.9*bound-1e-9 else "OK")
        assert margins[1]["peak_round"] == values.index(expected[1]) + 1
        assert margins[1]["archive"] == f"sample-{i}/round-{margins[1]['peak_round']}.zip"
        assert history["opening"] == "before" and history["closing"] == "after"
        cases.append(f"sample-{i}-oracle")
    assert export("watch", ["watch"], 0)["watch_slots"] == ["sample-1"]
    assert not export("stable", ["stable"], 0)["watch_slots"]
    strict = export("series", ["series"], 2)["rows"][0]["history"][0]
    assert strict["series_failures"][0]["failed"] == ["drift"]
    assert all(m["level"] == "OK" for m in strict["margins"])
    ripple = export("ripple", ["ripple"], 2)["rows"][0]["history"][0]
    assert [m["metric"] for m in ripple["margins"] if m["level"] == "OVER"] == ["ripple","ripple"]
    cases.extend(["series-only", "ripple-only", "watch-is-pass", "exact-bound", "signed-peak-after-resume"])
    for name, info in prior["reports"].items():
        result = export(name, info["lots"], info["status"])
        ref = read(chain / "moved" / name / "report.json")
        assert [x["decision"] for x in result["rows"]] == [x["decision"] for x in ref["rows"]]
        assert result["lots"][0]["reason"] == "REFERENCE_HOLD"
        assert any(r["shifted"] for r in result["lots"][0]["reference_checks"])
        assert result["rows"][1]["history"][0]["finding"] == "REVIEW"
        if name == "second-stop":
            capture = result["lots"][-1]["failed_capture"]
            assert capture["round"] == 2 and "OUTP?" in capture["errors"]["supply"]
            assert result["rows"][2]["history"][-1]["finding"] == "PENDING"
        if name == "third-stop":
            assert result["held_slots"] == ["sample-5","sample-6"]
            assert result["rows"][4]["history"][-1]["finding"] == "FAILED"
        if name == "complete":
            assert not any(result[k] for k in ("review_slots","watch_slots","held_slots"))
            assert not result["rows"][1]["history"][0]["latest"]
        if name == "review":
            assert result["review_slots"] == ["sample-6"]
            assert result["rows"][5]["history"][-1]["slot"] == "sample-2"
        if name == "limit":
            assert result["lots"][-1]["reason"] == "OPENING_REFERENCE"
            assert result["held_slots"] == ["sample-5","sample-6"]
        cases.append("chain-" + name)

    moved = root / "moved"
    moved.mkdir()
    for name in list(pins) + ["report-" + n for n in reports]:
        shutil.move(root / name, moved / name)
    folder = moved / "mixed"
    target = moved / "report-mixed"
    verify = ["lot-diagnose-verify", target, folder, pins["mixed"]]
    assert run(*verify, code=2) == mixed
    cases.append("relocated")
    reject("wrong-pin","lot-diagnose", invalid, folder, "f"*64, error="stale lot")
    reject("no-overwrite","lot-diagnose", target, folder, pins["mixed"], error="new output")
    reject("omitted-root","lot-diagnose", invalid, *args_for(["retry1","retry2"]), error="original stopped")
    reject("skipped-lot","lot-diagnose", invalid, *args_for(["original","retry2"]), error="does not match")
    reject("another-branch","lot-diagnose-verify", moved / "report-complete",
           *args_for(["original","retry1","retry2","suspect"]), error="output mismatch")
    for file in ("diagnosis.html","margins.csv","report.json"):
        f = target / file
        saved = f.read_bytes()
        f.write_bytes(saved + b" ")
        reject("edited-" + file, *verify, error="diagnosis output mismatch")
        f.write_bytes(saved)
    f = folder / "sample-4/round-2.zip"
    saved = f.read_bytes()
    f.write_bytes((folder / "sample-4/round-1.zip").read_bytes())
    reject("peak-substitution", *verify, error="chain or plan mismatch")
    f.write_bytes(saved)
    assert run(*verify, code=2) == mixed
    assert len(set(cases)) == len(cases) and len(cases) >= 70
    write(root / "summary.json", dict(cases=cases, checkpoints=pins, reports=reports))
    print("PASS lot diagnosis:",len(cases),"checks,",len(reports),"reports, signed margins and offline evidence")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="moonscpi-diagnosis-") as temp:
        exe = Path(sys.argv[1]).resolve()
        base = Path(temp)
        check_chain(exe, base / "chain")
        check_diagnosis(exe, base / "diagnosis", base / "chain")
