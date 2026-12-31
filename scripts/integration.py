"""Test the native CLI against a byte-level localhost SCPI fixture."""

import argparse
from contextlib import contextmanager
import csv
import hashlib
import io
import json
import math
from pathlib import Path
import re
import select
import shutil
import socket
import struct
import subprocess
import tempfile
import threading
import time
import xml.etree.ElementTree as ET
import zipfile

from quality_checks import check_quality
from transport_checks import check_transport
from readiness_checks import check_ready
from series_checks import check_series
from handover_checks import check_handover
from screen_checks import check_screen
from interval_checks import check_interval
from followup_checks import check_followup
from lot_checks import check_lot
from recovery_checks import check_recovery
from chain_checks import check_chain
from diagnosis_checks import check_diagnosis
from confirmation_checks import check_confirmation
from matrix_checks import check_matrix_work_order
from team_checks import check_team_workflow, instrument


ROOT = Path(__file__).resolve().parents[1]
IDN = b"*IDN?\n"
SCOPE_ID = b"MoonSCPI,SimScope,0001,1.0\r\n"
PREAMBLE = b"0,0,5,1,0.001,-0.001,1,0.02,-0.25,100\n"
SCOPE_FRAME = b"#15" + bytes([100, 125, 155, 90, 105]) + b"\n"
SCOPE = [(IDN, SCOPE_ID), (b":WAV:PRE?\n", PREAMBLE), (b":WAV:DATA?\n", SCOPE_FRAME)]
DMM = [(IDN, b"MoonSCPI,SimDMM,0002,1.0\n")] + [
    (b"READ?\n", raw) for raw in (b"+5.001E+0\r\n", b"4.999\n", b" 5.000 \n")
]
POWER = [
    (IDN, b"MoonSCPI,SimPSU,0003,1.0\n"),
    (b":MEAS:VOLT?\n", b"4.98\n"),
    (b":MEAS:CURR?\n", b"0.25\n"),
]


def call(binary, *args, status=0, cwd=None, timeout=15):
    result = subprocess.run(
        [str(binary), *map(str, args)], text=True, encoding="utf-8",
        capture_output=True, timeout=timeout, cwd=cwd,
    )
    assert result.returncode == status, (args, result.returncode, result.stdout, result.stderr)
    return result


@contextmanager
def fixture(sessions, *, truncate=False, delays=None, observe=None, closed=None, timeout=5, allow_reset=False):
    """Check exact requests and require each connection to close."""
    failures = []
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        listener.settimeout(timeout)
        def serve():
            try:
                for exchanges in sessions:
                    conn, _ = listener.accept()
                    with conn, conn.makefile("rb") as commands:
                        conn.settimeout(5)
                        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                        for command, reply in exchanges:
                            observed = commands.readline(512)
                            assert observed == command, (command, observed)
                            if observe:
                                observe(command, reply)
                            if delays and command in delays:
                                time.sleep(delays[command])
                            if reply is None:
                                # Leave the query unanswered until the client deadline.
                                assert not select.select([listener], [], [], 0.05)[0], (
                                    "another session connected before the current query finished"
                                )
                                continue
                            for fragment in (reply[:1], reply[1:3], reply[3:]):
                                if fragment:
                                    conn.sendall(fragment)
                                    time.sleep(0.003)
                        if truncate:
                            conn.shutdown(socket.SHUT_WR)
                        try:
                            assert commands.read(1) == b"", "client sent a command after the expected sequence"
                        except ConnectionResetError:
                            if not allow_reset or exchanges[-1][1] is not None:
                                raise
                    if closed:
                        closed(exchanges)
            except Exception as exc:
                failures.append(exc)

        worker = threading.Thread(target=serve, daemon=True)
        worker.start()
        try:
            yield listener.getsockname()
        finally:
            worker.join(timeout=7)
            assert not worker.is_alive(), "fixture session did not close"
            if failures:
                raise failures[0]


def query(binary, action, plan, exchanges, *, status=0, flags=()):
    with fixture([exchanges], truncate=action == "truncate") as (host, port):
        return call(binary, "run" if action == "truncate" else action, plan,
                    host, port, *flags, status=status)


def verify_readings(report, values, times=None):
    assert report["status"] == 0 and report["failure"] is None
    rows = report["readings"]
    assert len(rows) == len(values)
    for index, (row, value) in enumerate(zip(rows, values)):
        assert math.isclose(row["value"], value, abs_tol=1e-12), row
        assert row["passed"] is True
        if times is None:
            assert row["seconds"] is None
        else:
            assert math.isclose(row["seconds"], times[index], abs_tol=1e-12), row


def check_scenarios(binary, artifacts):
    for name, exchange, values, times in [
        ("scope", SCOPE, [-0.25, 0.25, 0.85, -0.45, -0.15], [-.002, -.001, 0, .001, .002]),
        ("dmm", DMM, [5.001, 4.999, 5.0], None),
        ("power", POWER, [4.98, 0.25], None),
    ]:
        plan = ROOT / "examples" / f"{name}.json"
        assert f"{len(exchange)} queries" in call(binary, "check", plan).stdout
        online = query(binary, "run", plan, exchange).stdout
        report = json.loads(online)
        verify_readings(report, values, times)
        assert report["identity"] == exchange[0][1].decode().strip()
        capture = query(binary, "capture", plan, exchange).stdout
        recorded = json.loads(capture)
        assert recorded["format"] == "moonscpi-trace-v1" and recorded["failure"] is None
        wire = [(item["query"], bytes.fromhex(item["wire_hex"])) for item in recorded["exchanges"]]
        assert wire == [(command.decode().strip(), raw) for command, raw in exchange]
        trace = artifacts / f"{name}.trace.json"
        trace.write_text(capture, encoding="utf-8")
        assert call(binary, "replay", plan, trace).stdout == online
        sheet = call(binary, "replay", plan, trace, "--csv").stdout
        rows = list(csv.DictReader(io.StringIO(sheet)))
        assert len(rows) == len(values)
        for row, value in zip(rows, values):
            assert math.isclose(float(row["value"]), value, abs_tol=1e-12)
            assert row["passed"] == "true"
        (artifacts / f"{name}.report.json").write_text(online, encoding="utf-8")
        (artifacts / f"{name}.csv").write_text(sheet, encoding="utf-8")
        print(f"PASS {name}: TCP report, byte-exact capture, offline replay and CSV")


def check_buffered_readings(binary, artifacts, root):
    plan = ROOT / "examples" / "dmm-buffered.json"
    output = artifacts / "buffered-readings"
    output.mkdir(exist_ok=True)
    preview = json.loads(call(binary, "check", plan, "--json").stdout)
    assert preview["format"] == "moonscpi-plan-requests-v1"
    assert preview["expected_idn"] == "MoonSCPI,SimDMM,DEMO,1.0" and preview["expected_idn_prefix"] is None
    requests = [{"query_number": n, "query": q, "mode": "text"}
                for n, q in enumerate(["*IDN?", "FETC?"], start=1)]
    assert preview["requests"] == requests
    (output / "requests.json").write_text(json.dumps(preview, indent=2), encoding="utf-8")
    scope = json.loads(call(binary, "check", ROOT / "examples" / "scope.json", "--json").stdout)
    assert [row["mode"] for row in scope["requests"]] == ["text", "text", "block-lf"]
    channels = json.loads(call(binary, "check", ROOT / "examples" / "keysight-e36300.json", "--json").stdout)
    assert channels["profile"] == "keysight-e36300"
    assert any(" (@" in row["query"] for row in channels["requests"])

    archive = root / "buffered session"
    with instrument(binary, root, "dmm") as (host, port):
        result = call(binary, "run", plan, host, port, "--output-dir", archive)
    report = json.loads(result.stdout)
    verify_readings(report, [5.001, 4.999, 5.0])
    recorded = json.loads((archive / "trace.json").read_bytes())
    assert [row["query"] for row in recorded["exchanges"]] == ["*IDN?", "FETC?"]
    assert [row["index"] for row in report["readings"]] == [0, 1, 2]
    assert all(row["unit"] == "V" for row in report["readings"])
    assert call(binary, "replay", archive / "plan.json", archive / "trace.json").stdout == result.stdout
    shutil.copytree(archive, output / "session", dirs_exist_ok=True)

    identity = (IDN, preview["expected_idn"].encode() + b"\r\n")
    cases = [
        ("short", [(b"FETC?\n", b"5,5\n")], "exactly 3", 0),
        ("extra", [(b"FETC?\n", b"5,5,5,5\n")], "exactly 3", 0),
        ("non-numeric", [(b"FETC?\n", b"5,bad,5\n")], "sample 2", 0),
        ("limit", [(b"FETC?\n", b"5,5.1,5\r\n")], None, 3),
    ]
    for name, replies, diagnostic, length in cases:
        response = query(binary, "run", plan, [identity, *replies], status=1 if diagnostic else 2)
        row = json.loads(response.stdout)
        assert len(row["readings"]) == length
        if diagnostic:
            assert diagnostic in row["failure"]
        else:
            assert [reading["passed"] for reading in row["readings"]] == [True, False, True]
        (output / f"{name}.json").write_text(response.stdout, encoding="utf-8")
    impostor = (IDN, b"MoonSCPI,SimDMM,DEMO,1.01\r\n")
    result = query(binary, "run", plan, [impostor], status=1)
    rejected = json.loads(result.stdout)
    assert "exact plan identity" in rejected["failure"] and rejected["readings"] == []
    (output / "wrong-identity.json").write_text(result.stdout, encoding="utf-8")

    normal = [identity, (b"FETC?\n", b"5.001,4.999,5\r\n")]
    drift = [identity, (b"FETC?\n", b"5.001,5.25,5\r\n")]
    before, _ = call_batch(binary, root, plan, [normal], 0, "buffered baseline")
    after, _ = call_batch(binary, root, plan, [drift], 2, "buffered candidate")
    _, details = read_diff(binary, before, after, root / "buffered diff", 2,
                           "--tolerances", ROOT / "examples" / "tolerances.json")
    changes = details[0]["readings"]
    assert changes["stable"] == 2 and changes["beyond_tolerance"] == 1
    assert changes["details"][0]["index"] == 1 and changes["details"][0]["verdict_changed"]
    package = root / "buffered-proof.zip"
    call(binary, "bundle", before, after, package, "--tolerances", ROOT / "examples" / "tolerances.json")
    verified = json.loads(call(binary, "bundle-verify", package).stdout)
    assert verified["diff_status"] == 2
    shutil.copyfile(package, output / package.name)
    (output / "comparison.json").write_text(json.dumps(details[0], indent=2), encoding="utf-8")
    print("PASS buffered DMM: request preview, exact identity, one-query acquisition, replay and baseline evidence")


def check_encodings(binary, root):
    baseline = json.loads((ROOT / "examples" / "scope.json").read_text(encoding="utf-8"))
    for encoding, fmt, raw, suffix in [
        ("u8", ">B", [0, 10, 35, 255], b"\n"),
        ("i8", ">b", [-128, -1, 10, 127], b"\r\n"),
        ("u16le", "<H", [0, 10, 35000, 65535], b""),
        ("i16le", "<h", [-32768, -1, 10, 32767], b"\n"),
        ("u16be", ">H", [0, 35, 35000, 65535], b"\r\n"),
        ("i16be", ">h", [-32768, -1, 35, 32767], b""),
    ]:
        width = struct.calcsize(fmt)
        payload = b"".join(struct.pack(fmt, n) for n in raw)
        end = {b"\n": "lf", b"\r\n": "crlf", b"": "none"}[suffix]
        baseline["steps"][0].update(encoding=encoding, terminator=end, min=-100000, max=100000)
        plan = root / f"{encoding}.json"
        plan.write_text(json.dumps(baseline), encoding="utf-8")
        preamble = f"{width - 1},0,4,1,0.5,1,2,0.25,-1,4\n".encode()
        frame = b"#1" + str(len(payload)).encode() + payload + suffix
        exchange = [SCOPE[0], (SCOPE[1][0], preamble), (SCOPE[2][0], frame)]
        report = json.loads(query(binary, "run", plan, exchange).stdout)
        verify_readings(report, [n * 0.25 - 2 for n in raw], [0, 0.5, 1, 1.5])
    print("PASS scope encodings: six layouts, LF/CRLF/no suffix, signed values and embedded control bytes")


def check_failures(binary, root):
    power = ROOT / "examples" / "power.json"
    scope = ROOT / "examples" / "scope.json"
    excessive = POWER[:2] + [(POWER[2][0], b"0.80\n")]
    result = query(binary, "run", power, excessive, status=2, flags=("--csv",))
    rows = list(csv.DictReader(io.StringIO(result.stdout)))
    assert [row["passed"] for row in rows] == ["true", "false"]
    assert [float(row["value"]) for row in rows] == [4.98, 0.8]
    print("PASS out-of-limit power: CSV retains both values and status is 2")

    mismatch = query(binary, "run", power, [(IDN, SCOPE_ID)], status=1)
    result = json.loads(mismatch.stdout)
    assert "identification" in result["failure"] and result["readings"] == []
    print("PASS identity mismatch: only *IDN? sent")

    truncated = SCOPE[:2] + [(SCOPE[2][0], SCOPE_FRAME[:-2])]
    report = json.loads(query(binary, "truncate", scope, truncated, status=1).stdout)
    assert "connection closed" in report["failure"] and not report["readings"]
    malformed = SCOPE[:2] + [(SCOPE[2][0], b"#14abcd\n")]
    report = json.loads(query(binary, "run", scope, malformed, status=1).stdout)
    assert "point counts" in report["failure"] and not report["readings"]
    print("PASS corrupt waveform: truncated and mismatched response lengths")

    stalled = POWER[:2] + [(POWER[2][0], None)]
    capture = query(binary, "capture", power, stalled, status=1, flags=("--timeout-ms", "200")).stdout
    trace = root / "timeout.trace.json"
    trace.write_text(capture, encoding="utf-8")
    replay = json.loads(call(binary, "replay", power, trace, status=1).stdout)
    assert "query 3 :MEAS:CURR?" in replay["failure"] and "Timeout" in replay["failure"]
    assert [row["value"] for row in replay["readings"]] == [4.98]
    wrong = call(binary, "replay", scope, trace, status=1)
    assert "request mismatch" in wrong.stderr
    print("PASS timeout and replay: completed reading retained, different request sequence rejected")

    invalid = root / "invalid.json"
    invalid.write_text('{"name":"n","steps":[{"kind":"scalar","name":"x","query":"RST;READ?"}]}',
                       encoding="utf-8")
    assert "one argument-free SCPI query" in call(binary, "check", invalid, status=1).stderr
    assert "invalid option" in call(binary, "run", power, "127.0.0.1", 5025,
                                    "--timeout-ms", 100, "--timeout-ms", 100, status=1).stderr
    print("PASS input validation: compound command and duplicate option rejected")


def check_adjusted_limits(binary, artifacts, root):
    stricter = json.loads((ROOT / "examples" / "power.json").read_text(encoding="utf-8"))
    stricter["steps"][1]["max"] = 0.2
    plan = root / "stricter_limits.json"
    plan.write_text(json.dumps(stricter), encoding="utf-8")
    result = call(binary, "replay", plan, artifacts / "power.trace.json", status=2)
    report = json.loads(result.stdout)
    assert report["failure"] is None
    assert [row["value"] for row in report["readings"]] == [4.98, 0.25]
    assert [row["passed"] for row in report["readings"]] == [True, False]
    print("PASS offline re-evaluation: revised limits applied to the original recording")


def verify_archive(binary, folder, source, report, expected_count, status):
    assert sorted(path.name for path in folder.iterdir()) == [
        "plan.json", "report.csv", "report.json", "session.json", "trace.json",
    ]
    assert (folder / "plan.json").read_bytes() == source.read_bytes()
    assert json.loads((folder / "report.json").read_bytes()) == report
    session = json.loads((folder / "session.json").read_bytes())
    assert session["format"] == "moonscpi-session-v1"
    assert session["started_unix_ms"] > 0
    assert session["finished_unix_ms"] >= session["started_unix_ms"]
    for key in ("status", "identity", "failure"):
        assert session[key] == report[key], key
    assert session["status"] == status and session["queries_planned"] == 3
    assert session["responses_recorded"] == expected_count
    replay_args = ("replay", folder / "plan.json", folder / "trace.json")
    assert json.loads(call(binary, *replay_args, status=status).stdout) == report
    assert call(binary, *replay_args, "--csv", status=status).stdout == (
        folder / "report.csv"
    ).read_text(encoding="utf-8")
    return report


def check_run_archives(binary, root):
    plan = ROOT / "examples" / "power.json"
    for case, readings, status in [
        ("pass", POWER, 0),
        ("limit", POWER[:2] + [(POWER[2][0], b"0.80\n")], 2),
        ("timeout", POWER[:2] + [(POWER[2][0], None)], 1),
    ]:
        folder = root / f"archive {case}"
        timeout_ms = 500 if case == "timeout" else 3000
        result = query(binary, "run", plan, readings, status=status,
                       flags=("--timeout-ms", timeout_ms, "--output-dir", folder))
        report = verify_archive(binary, folder, plan, json.loads(result.stdout),
                                2 if status == 1 else 3, status)
        if case == "timeout":
            assert "query 3 :MEAS:CURR?" in report["failure"]
            assert [row["value"] for row in report["readings"]] == [4.98]
        else:
            assert report["failure"] is None
            assert report["readings"][-1]["passed"] == (status == 0)

    existing = root / "archive pass"
    manifest = (existing / "session.json").read_bytes()
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        host, port = listener.getsockname()
        result = call(binary, "run", plan, host, port, "--output-dir", existing,
                      "--timeout-ms", 100, status=1)
        assert "cannot create a new output directory" in result.stderr
        assert not select.select([listener], [], [], 0.1)[0], (
            "existing archive must be rejected before network access"
        )
    assert (existing / "session.json").read_bytes() == manifest
    print("PASS one-session archives: pass, limit, timeout, replay and no overwrite")


def check_keysight_profile(binary, artifacts, root):
    """Use the documented commands with fabricated replies over a real TCP connection."""
    source = ROOT / "examples" / "keysight-e36300.json"
    identity = (IDN, b"Keysight Technologies,E36312A,SIM-TEST,1.0-1.0-1.0\n")
    exchange = [
        identity, (b"MEAS:VOLT? (@1)\n", b"+4.98000000E+00\n"),
        (b"MEAS:CURR? (@1)\n", b"+2.50000000E-01\n"),
    ]
    folder = root / "keysight-e36300"
    result = query(binary, "run", source, exchange, flags=("--output-dir", folder))
    report = verify_archive(binary, folder, source, json.loads(result.stdout), 3, 0)
    verify_readings(report, [4.98, 0.25])
    assert [row["unit"] for row in report["readings"]] == ["V", "A"]
    assert report["identity"] == identity[1].decode().strip()
    trace = json.loads((folder / "trace.json").read_bytes())
    assert [bytes.fromhex(item["wire_hex"]) for item in trace["exchanges"]] == [
        raw for _, raw in exchange
    ]
    shutil.copytree(folder, artifacts / folder.name, dirs_exist_ok=True)

    third = json.loads(source.read_bytes())
    for step in third["steps"]:
        step["channel"] = 3
        del step["unit"]
    plan = root / "channel3.json"
    plan.write_text(json.dumps(third), encoding="utf-8")
    alternate = [
        identity, (b"MEAS:VOLT? (@3)\n", b"4.99\n"),
        (b"MEAS:CURR? (@3)\n", b"0.19\n"),
    ]
    result = query(binary, "run", plan, alternate)
    report = json.loads(result.stdout)
    verify_readings(report, [4.99, 0.19])
    assert [row["unit"] for row in report["readings"]] == ["V", "A"]
    print("PASS E36300 simulation: exact per-channel queries, units and archived replay")

    wrong = [(IDN, b"Keysight Technologies,E3631A,SIM-TEST,1.0\n")]
    mismatch = query(binary, "run", source, wrong, status=1)
    report = json.loads(mismatch.stdout)
    assert "does not match keysight-e36300" in report["failure"] and not report["readings"]
    print("PASS E36300 identity mismatch: only *IDN? sent")

    legacy = call(binary, "replay", ROOT / "examples" / "power.json",
                  ROOT / "examples" / "trace-v1-power.json")
    verify_readings(json.loads(legacy.stdout), [4.98, 0.25])
    print("PASS v0.1.0 capture replays unchanged")


def call_batch(binary, root, plan, cases, status, label, ids=None):
    manifest = json.loads((ROOT / "examples" / "batch-three-boards.json").read_bytes())
    manifest["name"] = '电源批次 <&> "QA"'
    manifest["boards"] = manifest["boards"][:len(cases)]
    config = root / f"{label}.json"
    folder = root / label
    with fixture(cases) as (host, port):
        for index, item in enumerate(manifest["boards"]):
            item.update(host=host, port=port)
            if ids is not None:
                item["id"] = ids[index]
        config.write_text(json.dumps(manifest, ensure_ascii=False), encoding="utf-8")
        result = call(binary, "batch", plan, config, folder, "--timeout-ms", 500, status=status)
    summary = json.loads((folder / "summary.json").read_bytes())
    assert summary == json.loads(result.stdout)
    assert summary["format"] == "moonscpi-batch-v1" and summary["status"] == status
    assert summary["name"] == manifest["name"] and summary["timeout_ms"] == 500
    assert summary["started_unix_ms"] > 0
    assert (folder / "plan.json").read_bytes() == plan.read_bytes()
    assert (folder / "batch.json").read_bytes() == config.read_bytes()
    return folder, summary


def check_batch(binary, artifacts, root):
    plan = ROOT / "examples" / "power.json"
    timeout = POWER[:2] + [(POWER[2][0], None)]
    limit = POWER[:2] + [(POWER[2][0], b"0.80\n")]
    accepted = [
        (IDN, b"MoonSCPI,SimPSU,board-003,1.0\n"),
        (POWER[1][0], b"5.01\n"),
        (POWER[2][0], b"0.23\n"),
    ]
    folder, summary = call_batch(binary, root, plan, [timeout, limit, accepted], 1, "batch-mixed")
    assert [summary[key] for key in ("passed", "out_of_range", "errors")] == [1, 1, 1]
    assert sorted(path.name for path in folder.iterdir()) == [
        "batch.json", "board-001", "board-002", "board-003",
        "junit.xml", "plan.json", "summary.json",
    ]
    suite = ET.parse(folder / "junit.xml").getroot()
    assert suite.tag == "testsuite"
    assert suite.attrib == {"name": summary["name"], "tests": "3", "failures": "1", "errors": "1"}
    cases = suite.findall("testcase")
    assert [node.get("name") for node in cases] == ["001", "002", "003"]
    assert cases[0].find("error").get("type") == "measurement"
    assert cases[1].find("failure").get("type") == "threshold"
    assert cases[2].find("failure") is None and cases[2].find("error") is None
    for index, (item, node, status, values) in enumerate(zip(
        summary["boards"], cases, (1, 2, 0), ([4.98], [4.98, 0.8], [5.01, 0.23]), strict=True,
    ), start=1):
        assert item["id"] == f"{index:03}"
        assert item["status"] == status and item["archive"] == "board-" + item["id"]
        evidence = folder / item["archive"]
        report = json.loads((evidence / "report.json").read_bytes())
        verify_archive(binary, evidence, plan, report, 2 if status == 1 else 3, status)
        assert item["identity"] == report["identity"] and item["failure"] == report["failure"]
        assert [row["value"] for row in report["readings"]] == values
        assert item["readings"] == len(values) and item["out_of_range"] == int(status == 2)
        assert node.find("system-out").text == f'{item["archive"]}/report.json'
    assert "query 3 :MEAS:CURR?" in summary["boards"][0]["failure"]
    assert cases[0].find("error").text == summary["boards"][0]["failure"]
    shutil.copytree(folder, artifacts / "batch", dirs_exist_ok=True)
    check_batch_replay(binary, root, folder, summary)

    _, result = call_batch(binary, root, plan, [limit, POWER], 2, "batch-limit")
    assert [item["status"] for item in result["boards"]] == [2, 0]
    _, result = call_batch(binary, root, plan, [POWER], 0, "batch-pass")
    assert result["passed"] == 1
    print("PASS batch: runs after timeout and limit, archives all boards, validates JUnit and exits 0/1/2")


def check_batch_replay(binary, root, source, expected):
    recorded = root / "recorded"
    shutil.copytree(source, recorded)
    session = recorded / "board-002" / "session.json"
    payload = session.read_bytes()
    wrong = dict(json.loads(payload), identity="different instrument")
    session.write_text(json.dumps(wrong), encoding="utf-8")
    result = call(binary, "batch-replay", recorded, root / "inconsistent", status=1)
    assert "inconsistent session metadata: board-002/session.json" in result.stderr
    session.write_bytes(payload)
    # Later edits to a saved verdict must not change raw-data replay.
    (recorded / "board-002" / "report.json").write_text("{}", encoding="utf-8")
    stale = dict(expected, status=0, passed=3)
    (recorded / "summary.json").write_text(json.dumps(stale), encoding="utf-8")
    rejected = root / "contradictory-summary"
    result = call(binary, "batch-replay", recorded, rejected, status=1)
    assert "inconsistent batch totals" in result.stderr and not (rejected / "summary.json").exists()
    shutil.copyfile(source / "summary.json", recorded / "summary.json")
    output = root / "replayed"
    result = call(binary, "batch-replay", recorded, output, status=1)
    summary = json.loads(result.stdout)
    assert summary == json.loads((output / "summary.json").read_bytes())
    assert summary["mode"] == "replay" and summary["boards"] == expected["boards"]
    assert (output / "junit.xml").read_bytes() == (source / "junit.xml").read_bytes()
    for item in summary["boards"]:
        fresh = output / item["archive"]
        original = source / item["archive"]
        for file in ("trace.json", "report.json", "report.csv"):
            assert (fresh / file).read_bytes() == (original / file).read_bytes()
        assert json.loads((fresh / "session.json").read_bytes())["mode"] == "replay"
    call(binary, "batch-replay", source, output, status=1)

    (recorded / "board-003" / "plan.json").write_text("{}", encoding="utf-8")
    incomplete = root / "incomplete"
    error = call(binary, "batch-replay", recorded, incomplete, status=1)
    assert "board plan does not match" in error.stderr
    assert not (incomplete / "summary.json").exists()

    stale["boards"][0]["archive"] = "../board-001"
    (recorded / "summary.json").write_text(json.dumps(stale), encoding="utf-8")
    error = call(binary, "batch-replay", recorded, root / "unexpected", status=1)
    assert "batch completion marker does not match board" in error.stderr
    print("PASS offline batch replay: raw responses override cached verdicts, invalid input stays incomplete")


def check_batch_preflight(binary, root):
    plan = ROOT / "examples" / "power.json"
    config = root / "preflight.json"
    folder = root / "preflight"
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        host, port = listener.getsockname()
        board = {"id": "Dut", "host": host, "port": port}
        for second, diagnostic in [
            (dict(board, id="dut"), "duplicate batch board id"),
            (dict(board, id="../invalid"), "batch.boards[1].id"),
            (dict(board, id="okay", port=65536), "requires a host and an integer port"),
        ]:
            config.write_text(json.dumps({"name": "preflight", "boards": [board, second]}),
                              encoding="utf-8")
            result = call(binary, "batch", plan, config, folder, status=1)
            assert diagnostic in result.stderr
            assert not folder.exists()
        folder.mkdir()
        sentinel = folder / "keep.json"
        sentinel.write_bytes(b"unchanged")
        config.write_text(json.dumps({"name": "preflight", "boards": [board]}), encoding="utf-8")
        result = call(binary, "batch", plan, config, folder, status=1)
        assert "cannot create a new output directory" in result.stderr
        assert list(folder.iterdir()) == [sentinel] and sentinel.read_bytes() == b"unchanged"
        assert not select.select([listener], [], [], 0.1)[0], (
            "batch must reject all invalid input before network access"
        )
    print("PASS batch preflight: duplicate/path/port validation and no overwrite before network access")


def read_diff(binary, before, after, output, status, *flags):
    result = call(binary, "batch-diff", before, after, output, *flags, status=status)
    summary = json.loads(result.stdout)
    assert summary == json.loads((output / "summary.json").read_bytes())
    assert summary["format"] == "moonscpi-batch-diff-v1" and summary["status"] == status
    details = [json.loads((output / row["report"]).read_bytes()) for row in summary["boards"]]
    for row, detail in zip(summary["boards"], details, strict=True):
        assert (row["id"], row["status"]) == (detail["id"], detail["status"])
    return summary, details


def check_time_gates(binary, root):
    """Build real batch ZIPs; compare the exact decimal axes through the gate."""
    plan = ROOT / "examples/scope.json"
    batches = {}
    for key, axis in {
        "a": "1e-6,0,-1", "b": "1e-6,0.000001,0", "d": "1e-6,0.001,999",
        "g": "1e-9,1798600000,0", "h": "2e-9,1798600000,0",
        "i": "1e-9,1798600000,1", "j": "1e-9,1798600000,0",
    }.items():
        header = f"0,0,16,1,{axis},0.01,0,100\n".encode()
        wire = [SCOPE[0], (SCOPE[1][0], header),
                (SCOPE[2][0], b"#216" + bytes(range(100, 116)) + b"\n")]
        batches[key], _ = call_batch(binary, root, plan, [wire], 0, "time-" + key)

    def pack(a, b):
        path = root / f"time-{a}{b}.zip"
        call(binary, "bundle", batches[a], batches[b], path)
        result = json.loads(call(binary, "bundle-verify", path).stdout)
        return path, result

    pins = {a: pack(a, a)[1]["baseline_sha256"] for a in "abg"}
    for a, b, status in [("a", "b", 0), ("b", "d", 0), ("g", "h", 1),
                         ("g", "i", 1), ("g", "j", 0)]:
        path, result = pack(a, b)
        assert result["diff_status"] == status
        gate = call(binary, "bundle-gate", path, "--baseline-sha256", pins[a],
                    "--junit", path.with_suffix(".xml"), status=status)
        assert json.loads(gate.stdout)["errors"] == status
    print("PASS time gates: equivalent axes, sub-ULP interval and trigger differences")


def check_numeric_inputs(binary, root):
    for i, (literal, status) in enumerate([("0", 0), ("-1", 1), ("-1e-450", 1), ("1e-450", 1)]):
        plan = json.loads((ROOT / "examples/interval.json").read_bytes())
        plan["limits"]["drop"]["max_bias_mv"] = "probe"
        file = root / f"screen-number-{i}.json"
        file.write_text(json.dumps(plan).replace('"probe"', literal), encoding="utf-8")
        call(binary, "screen-order", file, status=status)
    print("PASS numeric screening: zero, negative and signed underflows")


def check_batch_diff(binary, artifacts, root):
    plan = ROOT / "examples" / "power.json"
    tolerance = ROOT / "examples" / "tolerances.json"
    before, _ = call_batch(binary, root, plan, [POWER, POWER, POWER], 0, "baseline",
                           ids=["Bench-A", "Bench-B", "Bench-C"])
    limit = POWER[:2] + [(POWER[2][0], b"0.80\n")]
    timeout = POWER[:2] + [(POWER[2][0], None)]
    within = [POWER[0], (POWER[1][0], b"4.985\n"), POWER[2]]
    after, _ = call_batch(binary, root, plan, [timeout, within, limit], 1, "current",
                          ids=["bench-c", "bench-a", "bench-b"])
    saved_before = (artifacts / "diff-baseline").resolve()
    saved_after = (artifacts / "diff-current").resolve()
    shutil.copytree(before, saved_before, dirs_exist_ok=True)
    shutil.copytree(after, saved_after, dirs_exist_ok=True)
    output = root / "diff"
    summary, details = read_diff(binary, saved_before, saved_after, output, 1,
                                 "--tolerances", tolerance)
    assert [summary[k] for k in ("passed", "changed", "incomparable")] == [1, 1, 1]
    assert [row["id"] for row in details] == ["Bench-A", "Bench-B", "Bench-C"]
    first, second, third = details
    assert first["current"]["trace"] == "board-bench-a/trace.json"
    assert first["readings"]["stable"] == 1 and first["readings"]["within_tolerance"] == 1
    assert math.isclose(first["readings"]["details"][0]["delta"], 0.005, abs_tol=1e-12)
    change = second["readings"]["details"][0]
    assert change["exceeds_tolerance"] and change["verdict_changed"]
    assert math.isclose(change["delta"], 0.55) and change["tolerance"] == .02
    assert third["reason"] == "measurement_error" and third["readings"]["incomparable"] == 1
    assert third["readings"]["details"][0]["reason"] == "missing_current"
    assert (output / "tolerances.json").read_bytes() == tolerance.read_bytes()
    shutil.copytree(output, artifacts / "diff", dirs_exist_ok=True)

    unchanged, _ = read_diff(binary, before, before, root / "same", 0)
    assert unchanged["passed"] == 3
    strict_plan = json.loads(plan.read_bytes())
    strict_plan["steps"][1]["max"] = 0.20
    stricter = root / "stricter.json"
    stricter.write_text(json.dumps(strict_plan), encoding="utf-8")
    old, _ = call_batch(binary, root, plan, [POWER], 0, "old single")
    stricter_archive, _ = call_batch(binary, root, stricter, [POWER], 2, "strict")
    _, verdict_details = read_diff(binary, old, stricter_archive, root / "verdict", 2)
    verdict = verdict_details[0]["readings"]["details"][0]
    assert verdict["delta"] == 0 and verdict["verdict_changed"] and not verdict["exceeds_tolerance"]
    _, missing = read_diff(binary, before, old, root / "missing boards", 1)
    assert [row["reason"] for row in missing] == ["missing_current_board"] * 3 + [
        "missing_baseline_board"
    ]
    invalid_tolerance = root / "invalid tolerance.json"
    invalid_tolerance.write_text('{"V":-0.01}', encoding="utf-8")
    rejected = root / "invalid diff"
    diagnostic = call(binary, "batch-diff", before, after, rejected,
                      "--tolerances", invalid_tolerance, status=1)
    assert "finite nonnegative" in diagnostic.stderr and not rejected.exists()
    print("PASS batch diff: reorders IDs, tolerances by unit, verdict-only change, missing board/reading and exits 0/1/2")


def rewrite_bundle(target, payload):
    with zipfile.ZipFile(target, "w") as bundle:
        for name, data in payload.items():
            bundle.writestr(name, data)


def approved_fingerprint(manifest):
    pinned = sorted(
        (entry for entry in manifest["files"]
         if entry["path"].startswith("baseline/") or entry["path"] == "comparison/tolerances.json"),
        key=lambda entry: entry["path"],
    )
    canonical = "moonscpi-baseline-v1\n" + "".join(
        f'{entry["sha256"]} {entry["size"]} {entry["path"]}\n' for entry in pinned
    )
    return hashlib.sha256(canonical.encode("ascii")).hexdigest()


def check_evidence_bundle(binary, artifacts, root):
    source = (artifacts / "diff-baseline").resolve()
    current = (artifacts / "diff-current").resolve()
    tolerance = ROOT / "examples" / "tolerances.json"
    package = root / "evidence.zip"
    created = json.loads(call(binary, "bundle", source, current, package,
                              "--tolerances", tolerance).stdout)
    assert created["action"] == "created" and created["diff_status"] == 1
    with zipfile.ZipFile(package) as bundle:
        assert bundle.testzip() is None
        assert len(bundle.namelist()) == len(set(bundle.namelist()))
        payload = {entry: bundle.read(entry) for entry in bundle.namelist()}
        raw_info = bundle.getinfo("current/board-bench-c/trace.json")
    manifest = json.loads(payload["manifest.json"])
    assert manifest["format"] == "moonscpi-evidence-v1"
    assert len(manifest["files"]) == created["files"] == len(payload) - 1
    assert created["baseline_sha256"] == approved_fingerprint(manifest)
    for entry in manifest["files"]:
        data = payload[entry["path"]]
        assert entry["path"] != "manifest.json"
        assert len(data) == entry["size"] and hashlib.sha256(data).hexdigest() == entry["sha256"]
    expect = json.loads(payload["comparison/summary.json"])
    assert (expect["baseline"], expect["current"]) == ("baseline", "current")
    assert payload["current/board-bench-c/trace.json"] == (
        current / "board-bench-c" / "trace.json"
    ).read_bytes()

    relocated = root / "relocated"
    relocated.mkdir()
    shutil.move(package, relocated / package.name)
    evidence = relocated / package.name
    extracted = relocated / "extracted"
    verified = json.loads(call(binary, "bundle-verify", evidence.name, "--extract",
                               "extracted", cwd=relocated).stdout)
    assert verified == dict(created, action="verified")
    assert sorted(path.relative_to(extracted).as_posix()
                  for path in extracted.rglob("*") if path.is_file()) == sorted(payload)
    for file, data in payload.items():
        assert (extracted / file).read_bytes() == data

    rebuilt = relocated / "rebuilt"
    result = call(binary, "batch-diff", "extracted/baseline", "extracted/current",
                  "rebuilt", "--tolerances", "extracted/comparison/tolerances.json",
                  status=1, cwd=relocated)
    observed = json.loads(result.stdout)
    observed.update(baseline="baseline", current="current")
    assert observed == expect
    for row in expect["boards"]:
        assert (rebuilt / row["report"]).read_bytes() == payload[f'comparison/{row["report"]}']
    call(binary, "batch-replay", "extracted/current", "replayed", status=1, cwd=relocated)
    call(binary, "bundle-verify", evidence, "--extract", extracted, status=1)
    shutil.copyfile(evidence, artifacts / "evidence.zip")
    print("PASS evidence bundle: independently verified ZIP/SHA-256 and relocated replay and comparison")

    raw_path = "current/board-bench-c/trace.json"
    altered = dict(payload)
    altered[raw_path] = payload[raw_path].replace(b"TimeoutError", b"OtherIoError", 1)
    assert altered[raw_path] != payload[raw_path]
    assert len(altered[raw_path]) == len(payload[raw_path])
    tampered = root / "altered.zip"
    rewrite_bundle(tampered, altered)
    rejected = root / "rejected extraction"
    result = call(binary, "bundle-verify", tampered, "--extract", rejected, status=1)
    assert f"SHA-256 mismatch: {raw_path}" in result.stderr and not rejected.exists()

    payload_bytes = bytearray(evidence.read_bytes())
    assert raw_info.compress_type == zipfile.ZIP_STORED
    name_size, extra_size = struct.unpack_from("<HH", payload_bytes, raw_info.header_offset + 26)
    offset = raw_info.header_offset + 30 + name_size + extra_size
    payload_bytes[offset] ^= 1
    crc_bad = root / "crc.zip"
    crc_bad.write_bytes(payload_bytes)
    result = call(binary, "bundle-verify", crc_bad, status=1)
    assert f"cannot read ZIP member {raw_path}:" in result.stderr and "CRC" in result.stderr

    missing = dict(payload)
    del missing[raw_path]
    incomplete = root / "missing.zip"
    rewrite_bundle(incomplete, missing)
    result = call(binary, "bundle-verify", incomplete, status=1)
    assert f"missing evidence file: {raw_path}" in result.stderr

    for name, diagnostic in [
        ("../outside.json", "unsafe ZIP member"),
        ("baseline/PLAN.json", "duplicate ZIP member"),
        ("comparison/extra.json", "unlisted evidence file"),
    ]:
        invalid = root / "unexpected.zip"
        rewrite_bundle(invalid, payload | {name: b"{}"})
        result = call(binary, "bundle-verify", invalid, "--extract", rejected, status=1)
        assert diagnostic in result.stderr and name in result.stderr
        assert not rejected.exists()

    symlink = root / "symlink.zip"
    link = zipfile.ZipInfo("comparison/link.json")
    link.create_system = 3
    link.external_attr = 0o120777 << 16
    rewrite_bundle(symlink, payload)
    with zipfile.ZipFile(symlink, "a") as archive:
        archive.writestr(link, b"summary.json")
    result = call(binary, "bundle-verify", symlink, "--extract", rejected, status=1)
    assert "unsafe ZIP member: comparison/link.json" in result.stderr and not rejected.exists()

    falsified = dict(payload)
    report = "comparison/board-Bench-A.json"
    falsified[report] = b"{}\n"
    for entry in manifest["files"]:
        if entry["path"] == report:
            entry.update(size=len(falsified[report]), sha256=hashlib.sha256(falsified[report]).hexdigest())
    falsified["manifest.json"] = json.dumps(manifest).encode()
    fake = root / "falsified.zip"
    rewrite_bundle(fake, falsified)
    result = call(binary, "bundle-verify", fake, status=1)
    assert f"recomputed report does not match: {report}" in result.stderr
    call(binary, "bundle", source, current, evidence, status=1)
    assert evidence.read_bytes() == (artifacts / "evidence.zip").read_bytes()
    print("PASS evidence rejection: localized CRC/SHA errors, missing/unsafe members and altered derived report")


def gate_case(binary, evidence, pin, output, status):
    return run_gate(binary, evidence, ["--baseline-sha256", pin], output, status)


def run_gate(binary, evidence, options, output, status):
    result = call(binary, "bundle-gate", evidence, *options,
                  "--junit", output, status=status)
    summary = json.loads(result.stdout)
    suite = ET.parse(output).getroot()
    assert summary["format"] == "moonscpi-gate-v1" and summary["status"] == status
    assert suite.tag == "testsuite"
    assert suite.get("failures") == str(summary["regressions"])
    assert suite.get("errors") == str(summary["errors"])
    assert int(suite.get("tests")) == summary["passed"] + summary["regressions"] + summary["errors"]
    return summary, suite, result


def restore_baseline(source, fixture):
    fixture_data = json.loads((ROOT / "examples" / fixture).read_bytes())
    for relative, data in fixture_data.items():
        file = source / relative
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(data.encode("utf-8"))


def check_regression_gate(binary, artifacts, root):
    source = root / "approved baseline"
    restore_baseline(source, "gate-baseline.json")
    plan = ROOT / "examples" / "power.json"
    tolerance = ROOT / "examples" / "tolerances.json"
    reports = root / "gate"
    reports.mkdir()
    unchanged = reports / "pass.zip"
    created = json.loads(call(binary, "bundle", source, source, unchanged,
                              "--tolerances", tolerance).stdout)
    approved_path = ROOT / "examples" / "approved-baseline.sha256"
    approved = approved_path.read_text(encoding="ascii").strip()
    with zipfile.ZipFile(unchanged) as bundle:
        assert approved == approved_fingerprint(json.loads(bundle.read("manifest.json")))
    assert approved == created["baseline_sha256"]
    shutil.copyfile(approved_path, reports / "approved-baseline.txt")
    summary, suite, _ = gate_case(binary, unchanged, approved, reports / "pass.xml", 0)
    assert summary["passed"] == 3 and summary["baseline_sha256"] == approved
    assert [case.get("name") for case in suite.findall("testcase")] == ["Bench-A", "Bench-B", "Bench-C"]

    limit = POWER[:2] + [(POWER[2][0], b"0.80\n")]
    higher, _ = call_batch(binary, root, plan, [POWER, limit, POWER], 2, "gate limit",
                           ids=["Bench-A", "Bench-B", "Bench-C"])
    regression = reports / "regression.zip"
    candidate = json.loads(call(binary, "bundle", source, higher, regression,
                                "--tolerances", tolerance).stdout)
    assert candidate["baseline_sha256"] == approved
    summary, suite, _ = gate_case(binary, regression, approved, reports / "regression.xml", 2)
    assert summary["regressions"] == 1 and summary["errors"] == 0
    case = suite.find("./testcase[@name='Bench-B']")
    assert case.find("failure").get("type") == "regression"
    assert case.find("system-out").text == "comparison/board-Bench-B.json"

    evidence = reports / "mixed.zip"
    call(binary, "bundle", source, artifacts / "diff-current", evidence,
         "--tolerances", tolerance)
    summary, suite, _ = gate_case(binary, evidence, approved, reports / "incomparable.xml", 1)
    assert summary["regressions"] == 1 and summary["errors"] == 1
    problem = suite.find("./testcase[@name='Bench-C']/error")
    assert problem.get("type") == "incomparable" and "TimeoutError" in problem.text

    with zipfile.ZipFile(evidence) as bundle:
        payload = {path: bundle.read(path) for path in bundle.namelist()}
    target = "current/board-bench-c/trace.json"
    corrupted = root / "corrupt-gate.zip"
    rewrite_bundle(corrupted, payload | {target: payload[target] + b"x"})
    missing = root / "missing-gate.zip"
    del payload[target]
    rewrite_bundle(missing, payload)
    for bad, predicate in [(corrupted, "SHA-256 mismatch"), (missing, "missing evidence file")]:
        summary, suite, _ = gate_case(binary, bad, approved, reports / f"{bad.stem}.xml", 1)
        error = suite.find("testcase/error")
        assert summary["baseline_sha256"] is None and error.get("type") == "evidence"
        assert predicate in error.text and target in error.text

    _, suite, _ = gate_case(binary, unchanged, "0" * 64, reports / "wrong-pin.xml", 1)
    assert "fingerprint mismatch" in suite.find("testcase/error").text
    edited_tolerance = root / "edited tolerance.json"
    edited_tolerance.write_text('{"V":0.01,"A":10}', encoding="utf-8")
    widened = root / "widened.zip"
    created = json.loads(call(binary, "bundle", source, higher, widened,
                              "--tolerances", edited_tolerance).stdout)
    assert created["baseline_sha256"] != approved
    _, suite, _ = gate_case(binary, widened, approved, reports / "tolerance-policy.xml", 1)
    assert "fingerprint mismatch" in suite.find("testcase/error").text

    edited = root / "edited plan"
    shutil.copytree(source, edited)
    modified = json.loads(plan.read_bytes())
    modified["steps"][1]["max"] = 2.0
    for file in edited.rglob("plan.json"):
        file.write_text(json.dumps(modified), encoding="utf-8")
    edited_bundle = root / "edited-plan.zip"
    call(binary, "bundle", source, edited, edited_bundle, "--tolerances", tolerance)
    _, suite, _ = gate_case(binary, edited_bundle, approved, reports / "plan-policy.xml", 1)
    assert "current/plan.json" in suite.find("testcase/error").text

    failing_baseline = root / "failing-baseline.zip"
    failure = json.loads(call(binary, "bundle", higher, higher, failing_baseline,
                              "--tolerances", tolerance).stdout)
    _, suite, _ = gate_case(binary, failing_baseline, failure["baseline_sha256"],
                            reports / "baseline-policy.xml", 1)
    assert suite.find("./testcase[@name='Bench-B']/error").get("type") == "baseline"

    existing = reports / "pass.xml"
    first = existing.read_bytes()
    call(binary, "bundle-gate", unchanged, "--baseline-sha256", approved,
         "--junit", existing, status=1)
    assert existing.read_bytes() == first
    check_baseline_catalog(binary, root, source, reports, tolerance)
    shutil.copytree(reports, artifacts / "gate", dirs_exist_ok=True)
    print("PASS regression gate: JUnit and exits 0/2/1 for pass, regression, timeout and damaged/missing evidence")
    print("PASS approved gate policy: independent SHA-256, fixed tolerance/plan, healthy baseline and no overwrite")


def check_baseline_catalog(binary, root, source, reports, tolerance):
    catalog_path = ROOT / "examples" / "baseline-catalog.json"
    catalog = json.loads(catalog_path.read_bytes())
    regular, pro = catalog["entries"]
    ids = ["Bench-A", "Bench-B", "Bench-C"]

    def check(evidence, label, entry, status, *, config=catalog_path, diagnostic=None):
        options = ["--catalog", config, "--board-model", entry["board_model"],
                   "--hardware-revision", entry["hardware_revision"]]
        summary, suite, result = run_gate(
            binary, evidence, options, reports / f"catalog-{label}.xml", status,
        )
        if diagnostic is None:
            assert summary["catalog_entry"] == entry
            assert summary["baseline_sha256"] == entry["baseline_sha256"]
            properties = dict((p.get("name"), p.get("value")) for p in suite.findall("properties/property"))
            assert properties == entry
        else:
            assert summary["catalog_entry"] is None and summary["baseline_sha256"] is None
            error = suite.find("testcase/error")
            assert error.get("type") == "policy"
            assert diagnostic in error.text and diagnostic in result.stderr
        return summary

    def bundle(baseline, current, name, *, limits=tolerance):
        path = reports / f"catalog-{name}.zip"
        call(binary, "bundle", baseline, current, path, "--tolerances", limits)
        return path

    plan = source / "plan.json"
    regular_current, _ = call_batch(binary, root, plan, [POWER] * 3, 0, "catalog regular", ids=ids)
    regular_zip = bundle(source, regular_current, "regular")
    assert check(regular_zip, "regular", regular, 0)["passed"] == 3
    assert check(reports / "regression.zip", "regression", regular, 2)["regressions"] == 1

    pro_source = root / "approved pro"
    restore_baseline(pro_source, "gate-baseline-pro.json")
    pro_plan = pro_source / "plan.json"
    # Preserve the literal plan prefix while varying the serial, field padding and framing.
    pro_power = [(IDN, b"MoonSCPI,SimPSU-Pro, OTHER-SERIAL , 2.0 \r\n")] + POWER[1:]
    pro_current, _ = call_batch(binary, root, pro_plan, [pro_power] * 2, 0, "catalog pro", ids=ids[:2])
    pro_limits = ROOT / "examples" / "tolerances-pro.json"
    pro_zip = bundle(pro_source, pro_current, "pro", limits=pro_limits)
    assert check(pro_zip, "pro", pro, 0)["passed"] == 2
    with zipfile.ZipFile(pro_zip) as archive:
        assert pro["baseline_sha256"] == approved_fingerprint(json.loads(archive.read("manifest.json")))

    check(pro_zip, "wrong-board", regular, 1, diagnostic="no approved baseline for RailBoard hardware A")
    check(regular_zip, "wrong-revision", dict(regular, hardware_revision="B"), 1,
          diagnostic="no approved baseline for RailBoard hardware B")
    swapped = bundle(source, pro_current, "swapped")
    check(swapped, "swapped", pro, 1,
          diagnostic="comparison/board-Bench-A.json baseline instrument mismatch")
    swapped_back = bundle(pro_source, regular_current, "swapped-back", limits=pro_limits)
    check(swapped_back, "swapped-back", regular, 1,
          diagnostic="comparison/board-Bench-A.json baseline instrument mismatch")
    check(bundle(pro_source, pro_current, "wrong-pro-tolerance"),
          "wrong-pro-tolerance", pro, 1, diagnostic="baseline or tolerance fingerprint mismatch")

    new_firmware = [(IDN, b"MoonSCPI,SimPSU,0003,2.0\n")] + POWER[1:]
    updated, summary = call_batch(binary, root, plan, [new_firmware] * 3, 0, "catalog updated", ids=ids)
    # A catalog can approve two firmware versions for the same board and instrument model.
    updated_zip = bundle(updated, updated, "updated-approved")
    with zipfile.ZipFile(updated_zip) as archive:
        updated_pin = approved_fingerprint(json.loads(archive.read("manifest.json")))
    updated_entry = dict(regular, id='railboard-a-psu-2.0', firmware="2.0", baseline_sha256=updated_pin)
    extended_catalog = root / "extended-catalog.json"
    extended_catalog.write_text(
        json.dumps(dict(catalog, entries=[regular, pro, updated_entry])), encoding="utf-8",
    )
    check(updated_zip, "updated-approved", updated_entry, 0, config=extended_catalog)
    check(regular_zip, "old-still-approved", regular, 0, config=extended_catalog)
    # Cached identities cannot hide a firmware change in the original response.
    accurate = (updated / "summary.json").read_bytes()
    for row in summary["boards"]:
        row["identity"] = "MoonSCPI,SimPSU,0003,1.0"
    (updated / "summary.json").write_bytes(json.dumps(summary, ensure_ascii=False).encode("utf-8"))
    rejected = root / "stale-identity.zip"
    error = call(binary, "bundle", source, updated, rejected, status=1)
    assert "inconsistent batch summary" in error.stderr and not rejected.exists()
    (updated / "summary.json").write_bytes(accurate)
    check(bundle(source, updated, "updated"), "updated", regular, 1,
          diagnostic="MoonSCPI/SimPSU firmware 2.0")
    mixed, _ = call_batch(binary, root, plan, [POWER, new_firmware, POWER], 0, "catalog mixed", ids=ids)
    check(bundle(source, mixed, "mixed"), "mixed", regular, 1,
          diagnostic="comparison/board-Bench-B.json current instrument mismatch")
    check(root / "widened.zip", "tolerances", regular, 1,
          diagnostic="baseline or tolerance fingerprint mismatch")
    no_idn, _ = call_batch(binary, root, plan, [POWER, [(IDN, None)], POWER], 1,
                           "catalog no identification", ids=ids)
    check(bundle(source, no_idn, "no-idn"), "no-idn", regular, 1,
          diagnostic="comparison/board-Bench-B.json current requires a four-field *IDN? response")
    bad_catalog = root / "invalid-catalog.json"
    for label, extra, diagnostic in [
        ("duplicate-id", dict(pro, id=regular["id"]), "duplicate baseline id"),
        ("duplicate-selector", dict(regular, id=pro["id"]), "duplicate baseline selector"),
        ("invalid-sha", dict(pro, baseline_sha256="not a digest"), "requires a 64-digit baseline SHA-256"),
        ("unknown-field", dict(pro, tolerance=0), "must contain the seven catalog fields"),
    ]:
        bad_catalog.write_text(json.dumps(dict(catalog, entries=[regular, extra])), encoding="utf-8")
        check(regular_zip, label, regular, 1, config=bad_catalog, diagnostic=diagnostic)
    bad_catalog.write_text('{"format":"one","format":"two","entries":[]}', encoding="utf-8")
    check(regular_zip, "duplicate-key", regular, 1, config=bad_catalog,
          diagnostic="invalid baseline catalog")
    check(regular_zip, "missing-file", regular, 1, config=root / "no-catalog.json",
          diagnostic="cannot read baseline catalog")
    print("PASS baseline catalog: two approved board/instrument configurations, linked JSON and JUnit")
    print("PASS catalog rejects wrong firmware, revision, swapped baseline, mixed/missing IDN and malformed approvals")


def find_binary():
    build = ROOT / "_build" / "native" / "release" / "build" / "cmd" / "moonscpi"
    for name in ("moonscpi.exe", "moonscpi"):
        if (build / name).is_file():
            return build / name
    raise FileNotFoundError("Build with: moon build --release --target native cmd/moonscpi")


def check_work_order(binary, artifacts, root):
    catalog = ROOT / "examples" / "baseline-catalog.json"
    inputs = root / "job-input"
    inputs.mkdir()
    for name in ("regular", "pro"):
        shutil.copyfile(artifacts / "gate" / f"catalog-{name}.zip", inputs / f"{name}.zip")
    pro = [(IDN, b"MoonSCPI,SimPSU-Pro,SIM-2,2.0\n")] + POWER[1:]
    wrong = [(IDN, b"MoonSCPI,SimPSU-Pro,SIM-2,3.0\n")]
    regression = POWER[:2] + [(POWER[2][0], b"0.30\n")]
    timeout = POWER[:2] + [(POWER[2][0], None)]

    with fixture([[POWER[0]]]) as (host, port):
        probe = json.loads(call(binary, "probe", host, port, "--timeout-ms", 500).stdout)
        assert probe["instrument_model"] == "SimPSU" and probe["firmware"] == "1.0"
    with fixture([[(IDN, b"missing firmware\n")]]) as (host, port):
        probe = call(binary, "probe", host, port, "--timeout-ms", 500, status=1)
        assert "four-field *IDN?" in probe.stderr

    approvals = json.loads(catalog.read_bytes())["entries"]
    config = root / "job.json"

    def job_document(host, port):
        groups = []
        for name, approval, ids in zip(("regular", "pro"), approvals, ("ABC", "AB")):
            boards = [
                dict(id=f"Bench-{board}", host=host, port=port,
                     serial=f"={name}-{board}", dut_firmware="dut-<v2>")
                for board in ids
            ]
            groups.append(dict(id=name, baseline_id=approval["id"],
                               baseline_zip=f"job-input/{name}.zip", boards=boards))
        return dict(format="moonscpi-job-v1", work_order='WO "<&>"', timeout_ms=500, groups=groups)

    def run_job(sessions, folder, status):
        with fixture(sessions) as (host, port):
            config.write_text(json.dumps(job_document(host, port)), encoding="utf-8")
            result = call(binary, "job-run", config.name, "--catalog", catalog,
                          "--output-dir", folder, status=status, cwd=root)
        summary = json.loads(result.stdout)
        assert summary == json.loads((folder / "summary.json").read_bytes())
        return summary

    # A bad second template rejects the entire job before the first connection.
    unopened = root / "must not start"
    with socket.socket() as unused:
        unused.bind(("127.0.0.1", 0))
        unused.listen()
        doc = job_document(*unused.getsockname())
        doc["groups"][1]["baseline_zip"] = "job-input/regular.zip"
        config.write_text(json.dumps(doc), encoding="utf-8")
        result = call(binary, "job-run", config.name, "--catalog", catalog,
                      "--output-dir", unopened, status=1, cwd=root)
        assert "fingerprint mismatch for pro" in result.stderr
        assert not unopened.exists() and not select.select([unused], [], [], 0)[0]

    folder = root / "job-output"
    # Every fixture session checks its full command sequence. The wrong firmware is queried
    # only for identity, and both groups continue after the earlier group's timeout.
    summary = run_job([POWER, regression, timeout, wrong, pro], folder, 1)
    assert (summary["passed"], summary["regressions"], summary["errors"]) == (2, 1, 2)
    assert [row["outcome"] for group in summary["groups"] for row in group["boards"]] == [
        "passed", "regression", "timeout", "identity_mismatch", "passed",
    ]
    assert summary["job_sha256"] == hashlib.sha256((folder / "job.json").read_bytes()).hexdigest()
    for group, approval in zip(summary["groups"], approvals):
        evidence = folder / group["evidence"]
        assert group["approval"] == approval
        assert group["evidence_sha256"] == hashlib.sha256(evidence.read_bytes()).hexdigest()
        with zipfile.ZipFile(evidence) as package:
            manifest = json.loads(package.read("manifest.json"))
            assert approved_fingerprint(manifest) == approval["baseline_sha256"]
            for row in group["boards"]:
                trace = json.loads(package.read(row["trace"]))
                comparison = json.loads(package.read(row["comparison"]))
                assert comparison["current"]["id"] == row["board"]
                assert row["dut_firmware"] == "dut-<v2>"
                if row["outcome"] == "identity_mismatch":
                    assert [exchange["query"] for exchange in trace["exchanges"]] == ["*IDN?"]
                    assert row["instrument_idn"].endswith(",3.0")
    with (folder / "summary.csv").open(encoding="utf-8", newline="") as stream:
        rows = list(csv.DictReader(stream))
    assert len(rows) == 5 and rows[0]["serial"] == "'=regular-A", rows
    assert [row["outcome"] for row in rows] == [
        row["outcome"] for group in summary["groups"] for row in group["boards"]
    ]
    html = (folder / "report.html").read_text(encoding="utf-8")
    assert "WO &quot;&lt;&amp;&gt;&quot;" in html and "dut-&lt;v2&gt;" in html
    assert 'href="group-pro/evidence.zip"' in html and "identity_mismatch" in html
    assert "https://" not in html and "<script" not in html

    relocated = root / "offline copy"
    shutil.copytree(folder, relocated, ignore=shutil.ignore_patterns("batch"))
    assert not (relocated / "job-input").exists()
    verified = call(binary, "job-verify", ".", "--catalog", catalog, status=1, cwd=relocated)
    assert json.loads(verified.stdout) == summary
    for name in ("summary.json", "summary.csv", "report.html"):
        target = relocated / name
        untouched = target.read_bytes()
        target.write_bytes(untouched + b"x")
        rejected = call(binary, "job-verify", ".", "--catalog", catalog, status=1, cwd=relocated)
        assert f"does not match {name}" in rejected.stderr and not rejected.stdout
        target.write_bytes(untouched)
    target = relocated / summary["groups"][1]["evidence"]
    target.write_bytes(target.read_bytes()[:30])
    rejected = call(binary, "job-verify", ".", "--catalog", catalog, status=1, cwd=relocated)
    assert "ZIP" in rejected.stderr and not rejected.stdout

    passed = root / "job-passed"
    assert run_job([POWER, POWER, POWER, pro, pro], passed, 0)["passed"] == 5
    changed = root / "job-regression"
    assert run_job([POWER, regression, POWER, pro, pro], changed, 2)["regressions"] == 1
    assert json.loads(call(binary, "job-verify", changed, "--catalog", catalog, status=2).stdout)["status"] == 2
    shutil.copytree(folder, artifacts / "work-order", dirs_exist_ok=True)
    print("PASS work order: read-only identity, approved mixed batches, regression, timeout and firmware rejection")
    print("PASS work order: JSON/CSV/HTML provenance, offline relocation, damaged evidence rejection and exits 0/2/1")


@contextmanager
def recovery_endpoints(regular, pro):
    """Force two endpoint lanes to overlap, then hold one interrupted session per lane."""
    barrier = threading.Barrier(2, timeout=8)
    paused = [threading.Event(), threading.Event()]
    listeners = [socket.socket(), socket.socket()]
    failures = []
    change = regular[:2] + [(regular[2][0], b"0.30\n")]
    scripts = [[regular, None, change, regular, regular], [pro, None, pro]]

    def serve(slot, listener):
        try:
            for index, messages in enumerate(scripts[slot]):
                conn, _ = listener.accept()
                with conn, conn.makefile("rb") as commands:
                    conn.settimeout(10)
                    if index == 0:
                        barrier.wait()  # A sequential implementation cannot pass this test.
                    if messages is None:
                        assert commands.readline(512) == IDN
                        assert not select.select([listener], [], [], 0.1)[0], "same endpoint opened concurrently"
                        paused[slot].set()
                    else:
                        for query, reply in messages:
                            assert commands.readline(512) == query
                            assert not select.select([listener], [], [], 0)[0], "same endpoint opened concurrently"
                            conn.sendall(reply)
                    try:
                        assert commands.read(1) == b"", "unexpected extra SCPI command"
                    except ConnectionResetError:
                        if messages is not None:
                            raise
        except Exception as error:
            failures.append(error)

    threads = []
    try:
        for slot, listener in enumerate(listeners):
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            listener.settimeout(12)
            worker = threading.Thread(target=serve, args=(slot, listener), daemon=True)
            worker.start()
            threads.append(worker)
        yield [item.getsockname() for item in listeners], paused
    finally:
        for item in listeners:
            item.close()
        for worker in threads:
            worker.join(timeout=13)
        assert not any(worker.is_alive() for worker in threads)
        if failures:
            raise failures[0]


def check_recoverable_jobs(binary, artifacts, root):
    catalog = ROOT / "examples" / "baseline-catalog.json"
    workspace = root / "resume workspace"
    config = root / "recovery-job.json"
    initial = root / "initial snapshot"
    final = root / "final snapshot"
    inputs = [root / "template-regular.zip", root / "template-pro.zip"]
    for name, target in zip(("regular", "pro"), inputs):
        shutil.copyfile(artifacts / "gate" / f"catalog-{name}.zip", target)
    pro = [(IDN, b"MoonSCPI,SimPSU-Pro,SIM-2,2.0\n")] + POWER[1:]
    expected = json.loads(catalog.read_bytes())["entries"]
    baseline_opts = ["--catalog", catalog]
    with recovery_endpoints(POWER, pro) as (addresses, paused):
        groups = []
        for (host, port), name, approval, ids, template in zip(
            addresses, ("regular", "pro"), expected, ("ABC", "AB"), inputs,
        ):
            boards = [
                dict(id=f"Bench-{board}", host=host, port=port, serial=f"={name}-{board}",
                     dut_firmware="dut-v3" if name == "regular" and board == "A" else "dut-<v2>")
                for board in ids
            ]
            groups.append(dict(id=name, baseline_id=approval["id"],
                               baseline_zip=template.name, boards=boards))
        config.write_text(json.dumps(dict(format="moonscpi-job-v1", work_order="WO-RECOVERY",
                                          timeout_ms=10000, groups=groups)), encoding="utf-8")
        process = subprocess.Popen(
            [str(binary), "job-start", str(config), "--catalog", str(catalog),
             "--workspace", str(workspace), "--parallel", "2"],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd=root,
        )
        try:
            assert all(event.wait(timeout=10) for event in paused), "capture did not reach both interrupted boards"
            paths = [workspace / f"group-{name}" / "board-Bench-A/1/checkpoint.json" for name in ("regular", "pro")]
            completed = {p: p.read_bytes() for p in paths}
            busy = call(binary, "job-resume", workspace, *baseline_opts, status=1)
            assert "workspace is busy" in busy.stderr
        finally:
            if process.poll() is None:
                process.kill()
            process.communicate(timeout=8)
        assert process.returncode != 0
        for name in ("regular", "pro"):
            attempt = workspace / f"group-{name}" / "board-Bench-B/1"
            assert attempt.is_dir() and not (attempt / "checkpoint.json").exists()
        early = call(binary, "job-snapshot", workspace, *baseline_opts, "--output-dir", initial, status=1)
        assert "resume unfinished board" in early.stderr and not initial.exists()
        for template in inputs:
            template.unlink()
        result = json.loads(call(binary, "job-resume", workspace, *baseline_opts, "--parallel", 2).stdout)
        assert (result["captured"], result["reused"]) == (3, 2)
        result = json.loads(call(binary, "job-resume", workspace, *baseline_opts).stdout)
        assert (result["captured"], result["reused"]) == (0, 5)
        assert all(p.read_bytes() == data for p, data in completed.items())
        initial_report = json.loads(call(binary, "job-snapshot", workspace, *baseline_opts,
                                         "--output-dir", initial, status=2).stdout)
        assert (initial_report["passed"], initial_report["regressions"], initial_report["errors"]) == (4, 1, 0)
        prior = workspace / "group-regular/board-Bench-B/2/checkpoint.json"
        prior_bytes = prior.read_bytes()
        result = json.loads(call(binary, "job-retest", workspace, "regular", "Bench-B", *baseline_opts).stdout)
        assert result["captured"] == 1 and prior.read_bytes() == prior_bytes
        assert (workspace / "group-regular/board-Bench-B/3/checkpoint.json").exists()
    result = json.loads(call(binary, "job-snapshot", workspace, *baseline_opts, "--output-dir", final).stdout)
    assert result["passed"] == 5 and result["regressions"] == result["errors"] == 0
    history = json.loads((final / "attempts.json").read_bytes())["boards"]
    assert [len(record["attempts"]) for record in history] == [1, 3, 1, 1, 2]
    assert history[1]["attempts"][0] is None and history[4]["attempts"][0] is None
    assert history[1]["attempts"][1] == json.loads(prior_bytes)
    junit = ET.parse(initial / "junit.xml").getroot()
    assert (junit.get("tests"), junit.get("failures"), junit.get("errors")) == ("5", "1", "0")
    assert ET.parse(final / "junit.xml").getroot().get("tests") == "5"
    call(binary, "job-verify", initial, *baseline_opts, status=2)
    call(binary, "job-verify", final, *baseline_opts)

    relocated = root / "portable work order"
    relocated.mkdir()
    zipped = relocated / "proof.zip"
    package = json.loads(call(binary, "job-pack", final, *baseline_opts, "--output", zipped).stdout)
    assert package["sha256"] == hashlib.sha256(zipped.read_bytes()).hexdigest()
    assert json.loads(call(binary, "job-verify-zip", zipped.name, *baseline_opts, cwd=relocated).stdout) == result
    with zipfile.ZipFile(zipped) as archive:
        members = {name: archive.read(name) for name in archive.namelist()}
    manifest = json.loads(members["manifest.json"])
    assert manifest["format"] == "moonscpi-job-bundle-v1"
    assert "attempts.json" in members and "junit.xml" in members and len(members) == 9
    assert result["attempts_sha256"] == hashlib.sha256(members["attempts.json"]).hexdigest()
    assert all(hashlib.sha256(members[entry["path"]]).hexdigest() == entry["sha256"]
               and len(members[entry["path"]]) == entry["size"] for entry in manifest["files"])
    corrupt = relocated / "corrupt.zip"
    rewrite_bundle(corrupt, members | {"summary.csv": members["summary.csv"] + b"x"})
    error = call(binary, "job-verify-zip", corrupt, *baseline_opts, status=1)
    assert "SHA-256 mismatch: summary.csv" in error.stderr and not error.stdout
    path = final / "attempts.json"
    history_bytes = path.read_bytes()
    edited = json.loads(history_bytes)
    edited["boards"][1]["attempts"].pop()
    path.write_text(json.dumps(edited), encoding="utf-8")
    error = call(binary, "job-verify", final, *baseline_opts, status=1)
    assert "does not match selected trace" in error.stderr
    path.write_bytes(history_bytes)
    edited["boards"][1]["attempts"] = history[1]["attempts"][1:]
    path.write_text(json.dumps(edited), encoding="utf-8")
    error = call(binary, "job-verify", final, *baseline_opts, status=1)
    assert "does not match summary.json" in error.stderr
    path.write_bytes(history_bytes)

    diff = json.loads(call(binary, "job-compare", initial, zipped, *baseline_opts, status=2).stdout)
    assert diff["before"]["pass_rate"] == 0.8 and diff["after"]["pass_rate"] == 1
    assert diff["changed_boards"] == 1 and diff["incomparable_boards"] == 0
    changed = [row for row in diff["boards"] if row["status"] == 2]
    assert changed[0]["board"] == "Bench-B" and changed[0]["readings"]["beyond_tolerance"] == 1
    mixed = json.loads(call(binary, "job-compare", artifacts / "work-order", zipped,
                            *baseline_opts, status=1).stdout)
    reasons = {(row["group"], row["board"]): row["reason"] for row in mixed["boards"]}
    assert reasons[("regular", "Bench-A")] == "dut_firmware_changed"
    assert reasons[("regular", "Bench-C")] == reasons[("pro", "Bench-A")] == "measurement_error"
    output = artifacts / "recovery"
    output.mkdir(exist_ok=True)
    shutil.copyfile(zipped, output / "proof.zip")
    shutil.copyfile(final / "junit.xml", output / "junit.xml")
    shutil.copyfile(initial / "junit.xml", output / "before-retest.xml")
    (output / "comparison.json").write_text(json.dumps(diff, indent=2), encoding="utf-8")
    print("PASS recovery: actual process kill, cross-endpoint overlap, same-endpoint serialization and workspace lock")
    print("PASS retest: preserves prior attempts, verifies relocated ZIP and JUnit, compares pass rates and measurements")


def check_reviewer_demo(binary, artifacts, root, version):
    demo = root / "reviewer demo"
    expected = {
        "power": (0, 2), "dmm": (0, 3), "scope": (0, 5), "power-drift": (2, 2),
        "wrong-instrument": (1, 0), "timeout": (1, 0), "scope-truncated": (1, 0),
    }
    summary = json.loads(call(binary, "demo", demo).stdout)
    assert summary["tool_version"] == version and summary["passed"] == len(expected)
    assert {row["id"]: (row["actual_exit"], row["readings"]) for row in summary["cases"]} == expected
    assert all(row["actual_exit"] == row["expected_exit"] for row in summary["cases"])
    assert json.loads((demo / "summary.json").read_bytes()) == summary
    junit = ET.parse(demo / "junit.xml").getroot()
    assert junit.get("tests") == "7" and junit.get("failures") == "0"
    assert {case.get("name") for case in junit.findall("testcase")} == set(expected)
    manifest = json.loads((demo / "manifest.json").read_bytes())
    assert manifest["format"] == summary["format"] == "moonscpi-review-demo-v2"
    page = (demo / "index.html").read_text(encoding="utf-8")
    assert "7 / 7" in page and "5.23 V" in page and "TimeoutError" in page
    assert page.count("<circle ") == 5 and page.count("<th scope='row'>") == len(expected)
    assert "<script" not in page and "https://" not in page
    links = re.findall(r"href='([^']+)'", page)
    assert len(links) == 2 * len(expected) + 3
    assert all((demo / name).is_file() for name in links)
    paths = {"summary.json", "junit.xml", "index.html"} | {
        f"{case}/{name}" for case in expected
        for name in ("plan.json", "report.json", "report.csv", "trace.json", "session.json")
    }
    assert manifest["tool_version"] == version
    assert len(manifest["files"]) == len(paths)
    assert {record["path"] for record in manifest["files"]} == paths
    for record in manifest["files"]:
        data = (demo / record["path"]).read_bytes()
        assert record["size"] == len(data) and record["sha256"] == hashlib.sha256(data).hexdigest()
    call(binary, "demo", demo, status=1)
    verify_dir = root / "moved evidence"
    demo.rename(verify_dir)
    assert json.loads(call(binary, "demo-verify", verify_dir.name, cwd=root).stdout) == summary
    shutil.copytree(verify_dir, artifacts / "reviewer-demo", dirs_exist_ok=True)
    # Even a matching manifest digest must not make edited HTML authoritative.
    page_path = verify_dir / "index.html"
    original = page_path.read_bytes()
    altered = original.replace(b"5.23 V", b"5.03 V")
    page_path.write_bytes(altered)
    marker = verify_dir / "manifest.json"
    saved = marker.read_bytes()
    html_entry = next(f for f in manifest["files"] if f["path"] == "index.html")
    html_entry["sha256"] = hashlib.sha256(altered).hexdigest()
    marker.write_text(json.dumps(manifest), encoding="utf-8")
    error = call(binary, "demo-verify", verify_dir, status=1)
    assert "recomputed demo does not match index.html" in error.stderr and not error.stdout
    page_path.write_bytes(original)
    marker.write_bytes(saved)
    print("PASS offline demo page: five waveform points, 17 local links, rehashed edit rejected")
    # Metadata must agree with replay even when a copy was re-indexed.
    session_file = verify_dir / "dmm" / "session.json"
    session_data = session_file.read_bytes()
    for change in ({"identity": "OTHER,DMM,1,0"}, {"failure": "invented"},
                   {"finished_unix_ms": 0}, {"started_unix_ms": None},
                   {"started_unix_ms": 0.5}, {"responses_recorded": 0}):
        changed = json.loads(session_data)
        changed.update(change)
        session_file.write_text(json.dumps(changed), encoding="utf-8")
        meta = json.loads(saved)
        entry = next(row for row in meta["files"] if row["path"] == "dmm/session.json")
        payload = session_file.read_bytes()
        entry.update(size=len(payload), sha256=hashlib.sha256(payload).hexdigest())
        marker.write_text(json.dumps(meta), encoding="utf-8")
        error = call(binary, "demo-verify", verify_dir, status=1)
        assert "inconsistent session metadata: dmm/session.json" in error.stderr
    session_file.write_bytes(session_data)
    marker.write_bytes(saved)
    assert json.loads(call(binary, "demo-verify", verify_dir).stdout) == summary
    print("PASS session cross-check: six re-indexed edits rejected, original restored")
    path = verify_dir / "power" / "report.csv"
    data = path.read_bytes()
    path.write_bytes(b"!" + data[1:])
    error = call(binary, "demo-verify", verify_dir, status=1)
    assert "recomputed demo does not match power/report.csv" in error.stderr and not error.stdout
    print("PASS reviewer demo: seven simulated cases, relocated evidence, overwrite and tamper rejection")


def check_configuration_work_order(binary, artifacts, root, version):
    output = root / "configuration work order"
    result = json.loads(call(binary, "demo-config", output).stdout)
    expected = {
        "normal": ("passed", 0), "config-rejected": ("configuration_mismatch", 1),
        "config-changed": ("configuration_changed", 1), "regression": ("regression", 2),
        "slow-query": ("passed", 0), "query-timeout": ("timeout", 1),
        "session-timeout": ("timeout", 1), "partial-close": ("disconnected", 1),
    }
    assert result == json.loads((output / "summary.json").read_bytes())
    assert result["passed"] == len(expected) and result["tool_version"] == version
    assert result["work_order_status"] == 1
    assert {row["board"]: (row["outcome"], row["status"])
            for row in result["work_order"]["groups"][0]["boards"]} == expected
    suite = ET.parse(output / "junit.xml").getroot()
    assert (suite.get("tests"), suite.get("errors"), suite.get("failures")) == ("8", "0", "0")
    assert {case.get("name") for case in suite.findall("testcase")} == set(expected)
    preview = json.loads((output / "requests.json").read_bytes())
    assert [row["query"] for row in preview["requests"]] == [
        "*IDN?", "CONF?", "SENS:VOLT:DC:RANG?", "SAMP:COUN?", "READ?", "FETC?",
    ]
    assert preview["session_timeout_ms"] == 1500 and preview["requests"][-1]["timeout_ms"] == 900
    rejected = [(IDN, b"MoonSCPI,SimDMM,DEMO,1.0\n"), (b"CONF?\n", b"VOLT:DC\r\n"),
                (b"SENS:VOLT:DC:RANG?\n", b"100\n")]
    actual = query(binary, "run", output / "plan.json", rejected, status=1)
    assert json.loads(actual.stdout)["readings"] == []

    moved = output.rename(root / "relocated configuration proof")
    archive = moved / "work-order"
    verified = json.loads(call(binary, "job-verify", "work-order", "--catalog",
                               "catalog.json", cwd=moved, status=1).stdout)
    assert verified == result["work_order"]
    for name, reason in [("query-timeout", "query deadline"), ("session-timeout", "session deadline"),
                         ("partial-close", "connection closed")]:
        board = archive / "group-dmm" / "batch" / f"board-{name}"
        raw = json.loads((board / "trace.json").read_bytes())
        assert len(raw["exchanges"]) == 5 and raw["exchanges"][-1]["query"] == "READ?"
        assert all(part in raw["failure"] for part in ("query 6 FETC?", "stage=read", "received_bytes=4", reason))
        replay = json.loads(call(binary, "replay", board / "plan.json", board / "trace.json", status=1).stdout)
        assert replay == json.loads((board / "report.json").read_bytes())
        assert [row["value"] for row in replay["readings"]] == [5.0]

    bundle_path = archive / "group-dmm" / "evidence.zip"
    with zipfile.ZipFile(bundle_path) as bundle:
        def board_report(name):
            return json.loads(bundle.read(f"comparison/board-{name}.json"))
        changed = board_report("config-changed")
        assert changed["reason"] == "configuration_changed" and changed["configuration_fields"] == ["range"]
        assert changed["readings"] is None
        assert [changed[side]["configuration"][1]["value"] for side in ("baseline", "current")] == [10, 11]
        mismatch = board_report("config-rejected")
        assert mismatch["reason"] == "configuration_mismatch" and mismatch["configuration_fields"] == ["range"]
        assert mismatch["readings"] is None
        assert board_report("regression")["readings"]["beyond_tolerance"] == 1
        assert board_report("slow-query")["readings"]["stable"] == 4
    compare = json.loads(call(binary, "job-compare", archive, archive, "--catalog",
                              moved / "catalog.json", status=1).stdout)
    rows = {row["board"]: row for row in compare["boards"]}
    assert rows["config-changed"]["reason"] == "configuration_changed"
    assert rows["config-rejected"]["reason"] == "configuration_mismatch"
    assert rows["config-rejected"]["configuration_fields"] == ["range"]
    junit = moved / "gate.xml"
    pin = result["work_order"]["groups"][0]["approval"]["baseline_sha256"]
    call(binary, "bundle-gate", bundle_path, "--baseline-sha256", pin, "--junit", junit, status=1)
    gate_cases = {case.get("name"): case for case in ET.parse(junit).getroot().findall("testcase")}
    assert "configuration fields: range" in gate_cases["config-changed"].find("error").text
    assert gate_cases["regression"].find("failure").get("type") == "regression"
    shutil.copytree(moved, artifacts / "configuration-work-order", dirs_exist_ok=True)
    print("PASS configuration work order: eight cases, verified gate, early stop and replay of partial captures")


def check_multi_bench(binary, artifacts, root, version):
    output = root / "bench simulation"
    summary = json.loads(call(binary, "demo-bench", output).stdout)
    expected = {
        "normal": 0, "identity": 1, "configuration-rejected": 1, "configuration-changed": 1,
        "timeout": 1, "disconnect": 1, "stale": 1, "drop": 2, "ripple": 2,
        "shared-endpoint": 0, "retest": 0, "relocated": 0, "tampered": 1,
    }
    assert summary == json.loads((output / "summary.json").read_bytes())
    assert summary["tool_version"] == version and summary["passed"] == len(expected)
    assert {row["case"]: row["observed_exit"] for row in summary["cases"]} == expected
    assert all(row["observed_exit"] == row["expected_exit"] for row in summary["cases"])
    junit = ET.parse(output / "junit.xml").getroot()
    assert (junit.get("tests"), junit.get("failures"), junit.get("errors")) == ("13", "0", "0")
    original = json.loads(call(binary, "bench-verify", output / "normal.zip").stdout)
    # The offline reader works after moving the complete directory away from its original path.
    moved = output.rename(root / "relocated multi instrument bench")
    normal = json.loads(call(binary, "bench-verify", "normal.zip", cwd=moved).stdout)
    assert normal == original
    metrics = {row["name"]: row for row in normal["report"]["metrics"]}
    assert math.isclose(metrics["drop"]["value_mv"], 20, abs_tol=1e-9)
    assert math.isclose(metrics["ripple"]["value_mv"], 30, abs_tol=1e-9)
    windows = [role["window"] for role in normal["report"]["roles"]]
    assert max(item["started_ms"] for item in windows) < min(item["finished_ms"] for item in windows)
    with zipfile.ZipFile(moved / "normal.zip") as archive:
        manifest = json.loads(archive.read("manifest.json"))
        assert len(manifest["files"]) == 7
        for item in manifest["files"]:
            member = archive.read(item["path"])
            assert len(member) == item["size"] and hashlib.sha256(member).hexdigest() == item["sha256"]
    for name in ("identity", "configuration-rejected"):
        blocked = json.loads(call(binary, "bench-verify", moved / f"{name}.zip").stdout)
        assert all(role["window"] is None and not role["report"]["readings"]
                   for role in blocked["report"]["roles"])
    for name, diagnosis in [("timeout", "query deadline"), ("disconnect", "connection closed")]:
        failed = json.loads(call(binary, "bench-verify", moved / f"{name}.zip").stdout)
        roles = {role["role"]: role for role in failed["report"]["roles"]}
        rows = {row["name"]: row for row in failed["report"]["metrics"]}
        assert all(word in roles["meter"]["report"]["failure"]
                   for word in (diagnosis, "FETC?", "stage=read", "received_bytes=5"))
        assert roles["supply"]["report"]["status"] == roles["scope"]["report"]["status"] == 0
        assert rows["drop"]["value_mv"] is None and rows["ripple"]["status"] == 0
    stale = json.loads(call(binary, "bench-verify", moved / "stale.zip").stdout)
    assert stale["report"]["metrics"][0]["reason"] == "capture_window_exceeded"
    recovered = json.loads(call(binary, "bench-verify", "retest.zip", "--previous",
                                "disconnect.zip", cwd=moved / "relocated").stdout)
    assert recovered["attempt"] == 2 and recovered["report"]["status"] == 0
    missing_link = call(binary, "bench-verify", "retest.zip", "--previous", "normal.zip", cwd=moved, status=1)
    assert "attempt history" in missing_link.stderr
    tampered = call(binary, "bench-verify", moved / "tampered.zip", status=1)
    assert "recomputed report does not match: report.json" in tampered.stderr

    for name, status, reason, tag in [
        ("configuration-changed", 1, "configuration_incomparable", "error"),
        ("drop", 2, "measurement_regression", "failure"),
        ("ripple", 2, "measurement_regression", "failure"),
    ]:
        path = moved / f"{name}-gate.xml"
        result = json.loads(call(binary, "bench-gate", moved / "normal.zip", moved / f"{name}.zip",
                                 "--baseline-sha256", normal["sha256"], "--junit", path, status=status).stdout)
        assert result["reason"] == reason and result["status"] == status
        assert ET.parse(path).getroot().find(f"testcase/{tag}") is not None
        if name.startswith("configuration"):
            assert result["configuration"] == [
                {"role": "meter", "reason": "configuration_changed", "fields": ["range"]}]
        else:
            assert [metric["name"] for metric in result["metrics"]] == [name]

    # Retest the installed command against independent byte fixtures, with a fresh endpoint map.
    supply = [(IDN, b"MoonSCPI,SimPSU,DEMO,1.0\n"), (b"OUTP?\n", b"1\n"), (b"MEAS:VOLT?\n", b"5.0\n")]
    meter = [(IDN, b"MoonSCPI,SimDMM,DEMO,1.0\n"), (b"CONF?\n", b"VOLT:DC\n"),
             (b"RANG?\n", b"10\n"), (b"FETC?\n", b"4975,4975,4975\n")]
    scope = [(IDN, b"MoonSCPI,SimScope,DEMO,1.0\n"), (b"WAV:FORM?\n", b"BYTE\n"),
             (b"WAV:PRE?\n", b"0,0,4,1,0.001,0,0,0.01,0,0\n"), (b"WAV:DATA?\n", b"#14\x00\x01\x02\x03\n")]
    layout = moved / "independent-layout.json"
    independent = moved / "independent-retest.zip"
    with fixture([supply]) as a, fixture([meter]) as b, fixture([scope]) as c:
        bindings = {role: {"host": host, "port": port}
                    for role, (host, port) in zip(("supply", "meter", "scope"), (a, b, c))}
        layout.write_text(json.dumps({"format": "moonscpi-bench-layout-v1", "roles": bindings}), encoding="utf-8")
        preview = json.loads(call(binary, "bench-check", moved / "plan.json", layout).stdout)
        assert [row["role"] for row in preview["roles"]] == ["supply", "meter", "scope"]
        actual = json.loads(call(binary, "bench-retest", moved / "disconnect.zip", layout, independent).stdout)
    assert actual == json.loads(call(binary, "bench-verify", independent, "--previous", moved / "disconnect.zip").stdout)
    assert actual["attempt"] == 2 and math.isclose(actual["report"]["metrics"][0]["value_mv"], 25, abs_tol=1e-9)

    # A deadline expiring while a verified endpoint waits at the barrier invalidates the joint attempt.
    stopped_plan = moved / "preflight-timeout-plan.json"
    plan = json.loads((moved / "plan.json").read_bytes())
    plan["roles"]["supply"]["session_timeout_ms"] = 120
    stopped_plan.write_text(json.dumps(plan), encoding="utf-8")
    stopped_layout = moved / "preflight-timeout-layout.json"
    with fixture([supply[:2]]) as a, fixture([meter[:3]], delays={b"RANG?\n": 0.35}) as b, fixture([scope[:2]]) as c:
        bindings = {role: {"host": host, "port": port}
                    for role, (host, port) in zip(("supply", "meter", "scope"), (a, b, c))}
        stopped_layout.write_text(json.dumps({"format": "moonscpi-bench-layout-v1", "roles": bindings}), encoding="utf-8")
        stopped = json.loads(call(binary, "bench-run", stopped_plan, stopped_layout,
                                  moved / "preflight-timeout.zip", status=1).stdout)
    assert all(role["window"] is None and not role["report"]["readings"] for role in stopped["report"]["roles"])
    assert "session deadline" in stopped["report"]["roles"][0]["report"]["failure"]
    shutil.copytree(moved, artifacts / "multi-bench", dirs_exist_ok=True)
    print("PASS multi-bench: 13 linked simulations, concurrency, measurement gate, independent retest and relocated evidence")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--artifacts", type=Path, default=ROOT / "_build" / "demo")
    args = parser.parse_args()
    binary = args.binary.resolve() if args.binary else find_binary()
    version = re.search(r'^version = "([^"]+)"', (ROOT / "moon.mod").read_text(), re.M)[1]
    assert call(binary, "--version").stdout.strip() == f"moonscpi {version}"
    args.artifacts.mkdir(parents=True, exist_ok=True)
    check_scenarios(binary, args.artifacts)
    with tempfile.TemporaryDirectory() as scratch:
        root = Path(scratch)
        check_encodings(binary, root)
        check_failures(binary, root)
        check_adjusted_limits(binary, args.artifacts, root)
        check_run_archives(binary, root)
        check_keysight_profile(binary, args.artifacts, root)
        check_batch(binary, args.artifacts, root)
        check_batch_preflight(binary, root)
        check_time_gates(binary, root)
        check_numeric_inputs(binary, root)
        check_batch_diff(binary, args.artifacts, root)
        check_evidence_bundle(binary, args.artifacts, root)
        check_regression_gate(binary, args.artifacts, root)
        check_work_order(binary, args.artifacts, root)
        check_recoverable_jobs(binary, args.artifacts, root)
        check_team_workflow(binary, args.artifacts, root, call)
        check_reviewer_demo(binary, args.artifacts, root, version)
        check_buffered_readings(binary, args.artifacts, root)
        check_configuration_work_order(binary, args.artifacts, root, version)
        check_multi_bench(binary, args.artifacts, root, version)
        check_matrix_work_order(binary, args.artifacts, root, call, fixture)
        check_recovery(binary, root / "lot-recovery")
        shutil.copytree(root / "lot-recovery", args.artifacts / "lot-recovery", dirs_exist_ok=True)
        check_chain(binary, root / "lot-chain")
        shutil.copytree(root / "lot-chain", args.artifacts / "lot-chain", dirs_exist_ok=True)
        check_diagnosis(binary, root / "diagnosis", root / "lot-chain")
        shutil.copytree(root / "diagnosis", args.artifacts / "diagnosis", dirs_exist_ok=True)
        check_confirmation(binary, root / "confirmation")
        shutil.copytree(root / "confirmation", args.artifacts / "confirmation", dirs_exist_ok=True)
        check_lot(binary, root / "lot")
        shutil.copytree(root / "lot", args.artifacts / "lot", dirs_exist_ok=True)
        check_followup(binary, root / "followup")
        shutil.copytree(root / "followup", args.artifacts / "followup", dirs_exist_ok=True)
        check_interval(binary, root / "interval")
        shutil.copytree(root / "interval", args.artifacts / "interval", dirs_exist_ok=True)
        check_screen(binary, root / "screen")
        shutil.copytree(root / "screen", args.artifacts / "screen", dirs_exist_ok=True)
        check_handover(binary, root / "handover")
        shutil.copytree(root / "handover", args.artifacts / "handover", dirs_exist_ok=True)
        check_series(binary, root / "series")
        shutil.copytree(root / "series", args.artifacts / "series", dirs_exist_ok=True)
        check_ready(binary, root / "readiness")
        shutil.copytree(root / "readiness", args.artifacts / "readiness", dirs_exist_ok=True)
        check_transport(binary, root / "transport", call)
        shutil.copytree(root / "transport", args.artifacts / "transport", dirs_exist_ok=True)
        check_quality(binary, root / "quality", call)
        shutil.copytree(root / "quality", args.artifacts / "quality", dirs_exist_ok=True)
    print(f"Replay evidence: {args.artifacts.resolve()}")


if __name__ == "__main__":
    main()
