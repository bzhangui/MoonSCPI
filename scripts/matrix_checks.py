"""Exercise the MoonBit matrix commands using independent TCP instrument scripts."""

from contextlib import ExitStack
import csv
import hashlib
import io
import itertools
import json
from pathlib import Path
import shutil
import subprocess
import threading
import xml.etree.ElementTree as ET
import zipfile


ROOT = Path(__file__).resolve().parents[1]
PLAN = ROOT / "examples" / "matrix-5v.json"
VOLTAGES = {"low": 4.75, "nominal": 5.0, "high": 5.25}
ROLES = ("supply", "meter", "scope")


def sessions(condition, drop, *, wrong=False, interrupted=False):
    volts = VOLTAGES[condition]
    setpoint = 5.0 if wrong and condition == "low" else volts
    supply = [(b"*IDN?\n", b"MoonSCPI,SimPSU,DEMO,1.0\n"),
              (b"OUTP?\n", b"1\n"), (b"VOLT?\n", f"{setpoint:.2f}\n".encode("ascii"))]
    meter = [(b"*IDN?\n", b"MoonSCPI,SimDMM,DEMO,1.0\n"), (b"CONF?\n", b"VOLT:DC\n"),
             (b"RANG?\n", b"10\n")]
    scope = [(b"*IDN?\n", b"MoonSCPI,SimScope,DEMO,1.0\n"), (b"WAV:FORM?\n", b"BYTE\n")]
    if not wrong:
        voltage = f"{volts:.2f}\n".encode("ascii")
        load = ",".join([str(round(volts * 1000) - drop)] * 3).encode("ascii") + b"\n"
        supply.append((b"MEAS:VOLT?\n", None if interrupted else voltage))
        meter.append((b"FETC?\n", None if interrupted else load))
        scope.extend([(b"WAV:PRE?\n", b"0,0,4,1,0.001,0,0,0.01,0,0\n"),
                      (b"WAV:DATA?\n", None if interrupted else b"#14\x00\x01\x02\x03\n")])
    return supply, meter, scope


def forge(source, target, changes, *, recalculate):
    with zipfile.ZipFile(source) as archive:
        files = {path: archive.read(path) for path in archive.namelist()}
    files.update(changes(files))
    if recalculate:
        manifest = json.loads(files["manifest.json"])
        for row in manifest["files"]:
            data = files[row["path"]]
            row.update(size=len(data), sha256=hashlib.sha256(data).hexdigest())
        files["manifest.json"] = json.dumps(manifest).encode()
    with zipfile.ZipFile(target, "w") as archive:
        for path, contents in files.items():
            archive.writestr(path, contents)


def check_matrix_work_order(binary, artifacts, root, call, fixture):
    workspace = root / "matrix-workspace"
    output = artifacts / "matrix-work-order"
    output.mkdir(parents=True, exist_ok=True)
    points = list(itertools.product(("A01", "A02"), VOLTAGES, range(1, 4)))
    settings = [(condition, 16 + 2 * repeat + (board == "A02")) for board, condition, repeat in points]
    sequence = [sessions(*settings[0]), sessions(*settings[1], interrupted=True)]
    sequence += [sessions(*setting) for setting in settings[1:]]
    sequence += [
        sessions("low", 18, wrong=True), sessions("low", 18),
        sessions("nominal", 100), sessions("nominal", 20),
    ]
    blocked = {role: threading.Event() for role in ROLES}
    disconnected = {role: threading.Event() for role in ROLES}

    def see(role, command, reply):
        if reply is None:
            blocked[role].set()

    def run(*args, status=0, cwd=None):
        return json.loads(call(binary, *args, status=status, cwd=cwd).stdout)

    def capture(action, point, *, status=0):
        return run(action, workspace, *point, "--confirm", point[1], status=status)

    def snapshot(name):
        path = root / f"{name}.zip"
        return path, run("matrix-pack", workspace, path)

    def gate(baseline, current, pin, name, status):
        junit = output / f"{name}.xml"
        junit.unlink(missing_ok=True)
        result = run("matrix-gate", baseline, current, "--baseline-sha256", pin, "--junit", junit, status=status)
        assert result["status"] == status
        return result, ET.parse(junit).getroot()

    with ExitStack() as stack:
        targets = {}
        for role, exchanges in zip(ROLES, zip(*sequence)):
            def observed(command, reply, role=role):
                see(role, command, reply)

            def closed(commands, role=role):
                if commands[-1][1] is None:
                    disconnected[role].set()

            host, port = stack.enter_context(fixture(
                exchanges, observe=observed, closed=closed, timeout=20, allow_reset=True,
            ))
            targets[role] = {"host": host, "port": port}
        layout = root / "matrix-layout.json"
        layout.write_text(json.dumps({"format": "moonscpi-bench-layout-v1", "roles": targets}), encoding="utf-8")
        init = run("matrix-init", PLAN, layout, workspace)
        assert init["status"] == 1 and init["missing"] == 18
        # Neither operator errors nor unknown points should contact a device.
        result = call(binary, "matrix-record", workspace, *points[0], "--confirm", "high", status=1)
        assert "confirmed condition" in result.stderr
        result = call(binary, "matrix-record", workspace, "UNKNOWN", "low", 1, "--confirm", "low", status=1)
        assert "unknown matrix point" in result.stderr
        first = capture("matrix-record", points[0])
        assert first["attempt"] == 1 and first["report"]["status"] == 0
        interrupted_path = workspace / "attempts" / "2-1.zip"
        cmd = [binary, "matrix-record", workspace, *points[1], "--confirm", "low", "--timeout-ms", 10000]
        with subprocess.Popen(list(map(str, cmd)), stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                assert all(event.wait(5) for event in blocked.values()), "capture never reached all three devices"
                assert proc.poll() is None and not interrupted_path.exists()
                busy = call(binary, "matrix-status", workspace, status=1)
                assert "workspace is busy" in busy.stderr
            finally:
                proc.kill()
                proc.communicate(timeout=5)
        assert proc.returncode != 0 and not interrupted_path.exists()
        assert all(event.wait(5) for event in disconnected.values()), "interrupted connections did not close"
        incomplete, partial = snapshot("interrupted")
        assert partial["passed"] == 1 and partial["missing"] == 17
        # Exercise recovery from a kill during the atomic write as well.
        residual = interrupted_path.with_suffix(".zip.part")
        residual.write_bytes(b"interrupted write")
        assert capture("matrix-record", points[0]) == first
        for point in points[1:]:
            result = capture("matrix-record", point)
            assert result["attempt"] == 1 and result["report"]["status"] == 0
        assert not residual.exists()
        baseline, normal = snapshot("normal")
        pin = hashlib.sha256(baseline.read_bytes()).hexdigest()
        assert normal["status"] == 0 and normal["passed"] == 18
        assert run("matrix-status", workspace) == normal
        assert {row["board"] for row in normal["points"]} == {"A01", "A02"}
        assert {row["condition"] for row in normal["points"]} == set(VOLTAGES)
        assert all(len(row["attempts"]) == 1 for row in normal["points"])
        assert len(normal["statistics"]) == 12
        for row in normal["statistics"]:
            expected = 20 + (row["board"] == "A02") if row["metric"] == "drop" else 30
            assert row["samples"] == 3 and abs(row["median_mv"] - expected) < 1e-8, row
        _, junit = gate(baseline, incomplete, pin, "interrupted-gate", 1)
        assert junit.get("errors") == "17"

        rejected = capture("matrix-retest", points[0], status=1)
        assert rejected["attempt"] == 2 and rejected["previous_sha256"] == first["sha256"]
        roles = rejected["report"]["roles"]
        assert all(role["window"] is None and not role["report"]["readings"] for role in roles)
        assert any("setpoint" in (role["report"]["failure"] or "") for role in roles)
        bad_config, wrong = snapshot("wrong-condition")
        assert wrong["passed"] == 17 and wrong["blocked"] == 1
        _, junit = gate(baseline, bad_config, pin, "wrong-condition-gate", 1)
        assert junit.get("errors") == "1"
        recovered = capture("matrix-retest", points[0])
        assert recovered["attempt"] == 3 and recovered["previous_sha256"] == rejected["sha256"]

        fault_point = ("A01", "nominal", 2)
        high = capture("matrix-retest", fault_point, status=2)
        assert high["report"]["metrics"][0]["value_mv"] > 99
        overlimit, fault = snapshot("overlimit")
        assert fault["passed"] == 17 and fault["failed"] == 1 and fault["status"] == 2
        stats = next(row for row in fault["statistics"] if
                     (row["board"], row["condition"], row["metric"]) == ("A01", "nominal", "drop"))
        assert abs(stats["median_mv"] - 22) < 1e-8 and abs(stats["max_mv"] - 100) < 1e-8
        assert abs(stats["spread_mv"] - 82) < 1e-8
        result, junit = gate(baseline, overlimit, pin, "overlimit-gate", 2)
        assert junit.get("failures") == "1"
        assert [row["point"] for row in result["points"] if row["status"]] == ["A01/nominal/2"]
        retest = capture("matrix-retest", fault_point)
        assert retest["attempt"] == 3 and retest["previous_sha256"] == high["sha256"]
        retested, recovered_summary = snapshot("retested")
        assert recovered_summary["passed"] == 18 and recovered_summary["status"] == 0
        changed = [i for i, (old, new) in enumerate(zip(normal["points"], recovered_summary["points"]))
                   if old != new]
        assert changed == [0, points.index(fault_point)], changed

    # Neither workspace nor the TCP servers are available to the verifier.
    shutil.rmtree(workspace)
    moved = output / "moved evidence"
    moved.mkdir(exist_ok=True)
    moved_baseline = moved / baseline.name
    moved_final = moved / retested.name
    shutil.copyfile(baseline, moved_baseline)
    shutil.copyfile(retested, moved_final)
    baseline.unlink()
    retested.unlink()
    assert run("matrix-verify", moved_final.name, cwd=moved) == recovered_summary
    _, junit = gate(moved_baseline, moved_final, pin, "moved-gate", 0)
    assert (junit.get("tests"), junit.get("failures"), junit.get("errors")) == ("18", "0", "0")
    _, junit = gate(moved_baseline, moved_final, "0" * 64, "unapproved-baseline", 1)
    assert junit.get("errors") == "1"
    with zipfile.ZipFile(moved_final) as archive:
        assert archive.testzip() is None
        rows = list(csv.DictReader(io.StringIO(archive.read("statistics.csv").decode())))
        assert len(rows) == 12 and all(row["samples"] == "3" for row in rows)
        assert ET.fromstring(archive.read("junit.xml")).get("tests") == "18"

    corrupt = root / "corrupt.zip"
    forge(moved_final, corrupt, lambda _: {"report.json": b"{}"}, recalculate=False)
    rejected = call(binary, "matrix-verify", corrupt, status=1)
    assert "mismatch" in rejected.stderr
    forged = root / "forged-report.zip"
    forge(moved_final, forged, lambda _: {"report.json": b"{}"}, recalculate=True)
    rejected = call(binary, "matrix-verify", forged, status=1)
    assert "recomputed report does not match" in rejected.stderr
    forged = root / "swapped-rounds.zip"
    a, b = "attempts/2-1.zip", "attempts/3-1.zip"
    forge(moved_final, forged, lambda files: {a: files[b], b: files[a]}, recalculate=True)
    rejected = call(binary, "matrix-verify", forged, status=1)
    assert "inconsistent attempt history" in rejected.stderr

    for proof in (incomplete, bad_config, overlimit):
        shutil.copyfile(proof, output / proof.name)
    (output / "summary.json").write_text(json.dumps({
        "boards": 2, "conditions": 3, "rounds_per_condition": 3, "nominal_rounds_passed": normal["passed"],
        "retested_rounds_passed": recovered_summary["passed"], "statistics_rows": len(normal["statistics"]),
        "baseline_sha256": pin,
        "cases": ["operator-confirmation", "wrong-instrument-condition", "single-round-limit",
                  "process-kill-and-resume", "targeted-retest", "portable-offline-recompute", "tamper-rejection"],
    }, indent=2) + "\n", encoding="utf-8")
    print("PASS matrix work order: 18 rounds, wrong condition, limit, kill/resume, targeted retest, relocation and tamper")
