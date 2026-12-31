"""Frozen simulation fixtures from v0.29.1–4 and fresh loopback checks.
No physical devices, network services or third-party Python packages required.
"""

import json
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import zipfile
from decimal import Decimal as D, getcontext
from pathlib import Path
from random import Random
from integration import call_batch, call


def dump(path, value):
    path.write_text(json.dumps(value), encoding="utf-8")


def archived(exe, a, source):
    rows = []

    def check(title, expected, *cmd):
        x = subprocess.run([exe, *cmd], cwd=a, capture_output=True, timeout=15)
        assert x.returncode == expected, (
            title,
            x.returncode,
            x.stdout[:240],
            x.stderr[:240],
        )
        rows.append(title)
        return x

    pin = (source / "pin.txt").read_text().strip()
    for tag, status in [
        ("base", 0),
        ("current", 2),
        ("swapped-folders", 1),
        ("swapped-traces", 1),
    ]:
        check(
            tag,
            status,
            "bundle-gate",
            source / (tag + ".zip"),
            "--baseline-sha256",
            pin,
            "--junit",
            tag + ".xml",
        )
    for num in [1, 2, 3, 4]:
        x = check(
            "archive " + str(num),
            0,
            "bundle-verify",
            source / ("v0.29." + str(num) + ".zip"),
        )
        assert json.loads(x.stdout)["diff_status"] == 2
    for n in [3987, 3988]:
        f = source / str(n)
        check("configuration " + str(n), 0, "bundle", f, f, str(n) + ".zip")
    for name in ["errors", "status", "out_of_range", "session-status", "board-status"]:
        check(name, 1, "bundle-verify", source / (name + ".zip"))
    out = a / "transports"
    out.mkdir()
    dump(
        out / "plan.json",
        dict(
            name="probe",
            expected_idn="LAB,DMM,S,1",
            steps=[
                dict(
                    name="dc",
                    kind="scalar",
                    query="READ?",
                    samples=2,
                    unit="V",
                    min=4.8,
                    max=5.2,
                )
            ],
        ),
    )
    results = []
    for ending in ["lf", "crlf", "cr"]:
        for mode in [
            "lf",
            "crlf",
            "split-id",
            "split-first",
            "split-all",
            "fragment-body",
        ] + (["cr"] if ending == "cr" else []):
            s = socket.socket()
            s.bind(("127.0.0.1", 0))
            s.listen()
            s.settimeout(3)
            term = {"lf": b"\n", "crlf": b"\r\n", "cr": b"\r"}[ending]
            dump(
                out / "endpoint.json",
                dict(
                    transport="tcp",
                    host="127.0.0.1",
                    port=s.getsockname()[1],
                    terminator=ending,
                ),
            )
            transcript = []

            def send():
                c, _ = s.accept()
                c.settimeout(1)
                c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                try:
                    with c:
                        for i, (cmd, word) in enumerate(
                            [
                                (b"*IDN?", b"LAB,DMM,S,1"),
                                (b"READ?", b"4.99"),
                                (b"READ?", b"5.01"),
                            ]
                        ):
                            line = b""
                            while not line.endswith(term):
                                ch = c.recv(1)
                                if not ch:
                                    return
                                line += ch
                            assert line == cmd + term, line
                            answer = word + (
                                {"lf": b"\n", "cr": b"\r"}.get(mode, b"\r\n")
                            )
                            split = (
                                mode == "split-all"
                                or (mode == "split-id" and i == 0)
                                or (mode == "split-first" and i == 1)
                            )
                            cut = -1 if split else 2 if mode == "fragment-body" else 0
                            transcript.append([line.decode(), answer.decode(), cut])
                            if cut:
                                c.sendall(answer[:cut])
                                time.sleep(0.045)
                            c.sendall(answer[cut:])
                except OSError:
                    pass
                finally:
                    s.close()

            t = threading.Thread(target=send, daemon=True)
            t.start()
            x = subprocess.run(
                [
                    exe,
                    "instrument-run",
                    "plan.json",
                    "endpoint.json",
                    "--timeout-ms",
                    "1000",
                ],
                capture_output=True,
                cwd=out,
                timeout=6,
            )
            t.join(2)
            assert not t.is_alive() and len(transcript) == 3, transcript
            results.append(
                dict(
                    ending=ending,
                    mode=mode,
                    transcript=transcript,
                    code=x.returncode,
                    stdout=x.stdout.decode(),
                    stderr=x.stderr.decode(),
                )
            )
            if x.returncode:
                print(ending, mode, x.returncode, x.stdout[:135], x.stderr[:60])

    for case in results:
        ok = case["code"] == 0 and [
            z["value"] for z in json.loads(case["stdout"])["report"]["readings"]
        ] == [4.99, 5.01]
        assert ok, case
        rows.append(ok)

    assert len(rows) == 34
    print("PASS independent: 34/34 including 19 TCP framing cases")


def decimal_oracle(exe, a):
    getcontext().prec = 100
    b = a / "precision"
    b.mkdir()
    rng = Random(20261231)

    def replay(t, steps):
        dump(b / "trace.json", t)
        dump(b / "plan.json", dict(name="audit", steps=steps))
        x = subprocess.run(
            [exe, "replay", "plan.json", "trace.json"], cwd=b, capture_output=True
        )
        return x.returncode, json.loads(x.stdout) if x.stdout else {
            "failure": x.stderr.decode()[:130]
        }

    def frame(q, wire, mode="text"):
        return dict(query=q, mode=mode, wire_hex=wire.hex())

    def trace(*entries):
        return dict(
            format="moonscpi-trace-v1",
            exchanges=[frame("*IDN?", b"LAB,SCOPE,S1,1.0\n"), *entries],
            failure=None,
        )

    faults = []
    count = 0
    time_miss = 0
    voltage_miss = 0
    for i in range(280):
        n = 35
        raw = bytes(rng.randrange(256) for k in range(n))
        values = [
            rng.choice([1e-9, 2.5e-6, 1e-10, 4e-12, 0.001, 1e-15, 0.1, 1 / 3]),
            rng.choice([0, 1.2e9, -1.2e9, 0.0004, -0.002, 0.0, 0.1]),
            rng.choice([0, 100, -100, 2.5, -0.5, 12.34]),
            rng.choice([0.01, 0.02, -0.1, 0.003125, -0.005, 0.002, 1.1e-5, 1 / 30]),
            rng.choice([4.9, 0, 1, 0.02, 5.1234, 0.3]),
            rng.choice([0, -2, 100, 133.01, 150.5, 32]),
        ]
        dx, ox, rx, dy, oy, ry = map(lambda x: D(str(x)), values)
        voltage = [(D(x) - ry) * dy + oy for x in raw]
        time = [(D(k) - rx) * dx + ox for k in range(n)]
        limit = float(rng.choice(voltage))
        pre = ("0,0,35,1," + ",".join(map(str, values)) + "\n").encode()
        t = trace(
            frame("WAV:PRE?", pre),
            frame("WAV:DATA?", b"#235" + raw + b"\n", "block-lf"),
        )
        step = dict(
            name="ch1",
            kind="waveform",
            encoding="u8",
            preamble="WAV:PRE?",
            query="WAV:DATA?",
            unit="V",
            terminator="lf",
            max=limit,
        )
        code, data = replay(t, [step])
        truth = [v <= D(str(limit)) for v in voltage]
        assert len(data.get("readings", [])) == n, (i, code, data.get("failure"))
        for k, item in enumerate(data["readings"]):
            count += 1
            time_miss += int(float(time[k]) != float(item["seconds"]))
            voltage_miss += int(float(voltage[k]) != float(item["value"]))
            if truth[k] != item["passed"] or code != (0 if all(truth) else 2):
                faults.append([i, k, str(voltage[k]), item, limit])
                dump(b / f"{i}.json", [step, t])
    assert count == 9800 and not faults and time_miss == 0 and voltage_miss == 0, (
        faults[:1],
        time_miss,
        voltage_miss,
    )
    print("PASS Decimal: 9800 waveform points, times, values and verdicts")


def captures(exe, a):
    plan = a / "meter.json"
    dump(
        plan,
        dict(
            name="rail",
            steps=[dict(name="volts", kind="scalar", query="READ?", unit="V")],
        ),
    )

    def meter(value):
        return [(b"*IDN?\n", b"LAB,DMM,1,1.0\n"), (b"READ?\n", value)]

    before, _ = call_batch(
        exe, a, plan, [meter(b"4.9\n"), meter(b"5.1\n")], 0, "before"
    )
    after, _ = call_batch(exe, a, plan, [meter(b"5.1\n"), meter(b"4.9\n")], 0, "after")
    proof = a / "good.zip"
    assert (
        json.loads(call(exe, "bundle", before, after, proof).stdout)["diff_status"] == 2
    )
    call(exe, "bundle-verify", proof)
    # A fresh, correctly bound replay must remain comparable.
    restored = a / "copy"
    call(exe, "batch-replay", before, restored)
    copy = a / "copy.zip"
    baseline = json.loads(call(exe, "bundle", before, restored, copy).stdout)
    call(
        exe,
        "bundle-gate",
        copy,
        "--baseline-sha256",
        baseline["baseline_sha256"],
        "--junit",
        a / "copy.xml",
    )
    for part in ["trace.json", "session.json", "folder"]:
        bad = a / part
        shutil.copytree(after, bad)
        for dest, src in [("001", "002"), ("002", "001")]:
            origin = after / ("board-" + src)
            target = bad / ("board-" + dest)
            if part == "folder":
                shutil.copytree(origin, target, dirs_exist_ok=True)
            else:
                shutil.copyfile(origin / part, target / part)
        rejected = a / (part + ".zip")
        call(exe, "bundle", before, bad, rejected, status=1)
        assert not rejected.exists()
        call(exe, "batch-replay", bad, a / (part + "-replayed"), status=1)
        call(exe, "batch-diff", before, bad, a / (part + "-diff"), status=1)
    setup = json.loads(plan.read_bytes())
    setup["configuration_checks"] = [
        dict(name="channel", query="ROUT:SCAN?", equals="OK")
    ]
    dump(plan, setup)
    for size in [3987, 3988, 16384]:
        cases = [
            [(b"*IDN?\n", b"LAB,DMM,1,1.0\n"), (b"ROUT:SCAN?\n", b"X" * size + b"\n")]
        ]
        home, _ = call_batch(exe, a, plan, cases, 1, "long-" + str(size))
        trace = json.loads((home / "board-001/trace.json").read_bytes())
        assert len(trace["failure"]) <= 4096 and len(trace["exchanges"]) == 2
        assert bytes.fromhex(trace["exchanges"][-1]["wire_hex"]) == cases[0][-1][1]
        restored = a / ("restored-" + str(size))
        call(exe, "batch-replay", home, restored, status=1)
        assert (restored / "summary.json").is_file()
        call(exe, "bundle", home, restored, a / ("new-" + str(size) + ".zip"))
    print("PASS live batch bindings and long configuration diagnostics")


def main():
    exe = (
        Path(sys.argv[1]).resolve()
        if len(sys.argv) > 1
        else Path(__file__).resolve().parents[1]
        / "_build/native/release/build/cmd/moonscpi"
        / ("moonscpi.exe" if sys.platform == "win32" else "moonscpi")
    )
    with tempfile.TemporaryDirectory(prefix="moonscpi-boundary-") as tmp:
        root = Path(tmp)
        source = root / "fixtures"
        with zipfile.ZipFile(Path(__file__).with_name("review_cases.zip")) as package:
            package.extractall(source)
        archived(exe, root, source)
        captures(exe, root)
        decimal_oracle(exe, root)


if __name__ == "__main__":
    main()
