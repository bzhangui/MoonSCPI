"""Independent loopback fixtures for the MoonBit production commands."""
from contextlib import ExitStack, contextmanager
from copy import deepcopy
from pathlib import Path
import hashlib
import json
import math
import shutil
import socket
import subprocess
import threading
import zipfile

EXAMPLE = Path(__file__).resolve().parents[1] / "examples/quality-lot.json"
IDS = dict(supply="SimPSU", meter="SimDMM", scope="SimScope", load="SimLoad")
VOLTAGES = {"VOLT:LOW?": 4.75, "VOLT:NOMINAL?": 5.0, "VOLT:HIGH?": 5.25}


class Station:
    def __init__(self):
        self.volts = 5.0
        self.drop = 20
        self.load_current = 0.9
        self.override = {}
        self.probes = []
        self.commands = []
        self.start_barrier = None
        self.cycles = 0
        self.block = threading.Event()
        self.waiting = threading.Event()
        self.lock = threading.Lock()

    def respond(self, role, query):
        with self.lock:
            self.commands.append((role, query))
        if (role, query) in self.override:
            return self.override[role, query]
        if query == "*IDN?":
            return f"MoonSCPI,{IDS[role]},DEMO,1.0"
        if query in VOLTAGES:
            if self.start_barrier is not None:
                self.start_barrier.wait()
                self.start_barrier = None
            self.load_current = 0.9 if self.load_current == 0.5 else 0.5
            self.volts = VOLTAGES[query]
            return self.volts
        if query == "SENS:VOLT?":
            return self.probes.pop(0) if self.probes else self.volts
        if query == "READ?":
            self.cycles += 1
            if self.block.is_set() and self.cycles == 51:
                self.waiting.set()
                return None
            if self.cycles in (80, 81, 82):
                return 6
            if self.cycles == 120:
                return None
            return 5 + self.cycles / 100000
        if query == "MEAS:VOLT?":
            return self.volts if role == "supply" else self.volts - self.drop / 1000
        if query == "MEAS:CURR?":
            return self.load_current / 0.9 if role == "supply" else self.load_current
        if query == "MEAS:POW?":
            return self.load_current * (self.volts - self.drop / 1000)
        if query == "FETC?":
            return ",".join([str(round(1000 * self.volts) - self.drop)] * 3)
        replies = {"CONF?": "VOLT:DC", "RANG?": 10, "OUTP?": 1, "FUNC?": "CC",
                   "WAV:FORM?": "BYTE", "WAV:PRE?": "0,0,4,1,0.001,0,0,0.01,0,0",
                   "WAV:DATA?": b"#14\x00\x01\x02\x03\n"}
        return replies[query]


@contextmanager
def endpoint(station, role):
    stop = threading.Event()
    errors = []
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(8)
        listener.settimeout(0.2)

        def serve():
            while not stop.is_set():
                try:
                    client, _ = listener.accept()
                except TimeoutError:
                    continue
                try:
                    with client, client.makefile("rb") as stream:
                        client.settimeout(6)
                        for raw in stream:
                            reply = station.respond(role, raw.decode().strip())
                            if reply is None:
                                if station.waiting.is_set() and station.block.is_set():
                                    stream.read(1)
                                break
                            client.sendall(reply if isinstance(reply, bytes) else f"{reply}\n".encode())
                except (ConnectionResetError, ConnectionAbortedError, BrokenPipeError):
                    pass
                except Exception as error:
                    errors.append(error)
                    break

        thread = threading.Thread(target=serve, daemon=True)
        thread.start()
        try:
            yield dict(host="127.0.0.1", port=listener.getsockname()[1])
        finally:
            stop.set()
            thread.join(7)
            assert not thread.is_alive() and not errors, errors


def check_quality(binary, output, call):
    output.mkdir(parents=True)
    plan = json.loads(EXAMPLE.read_bytes())
    faults = []

    def write(name, value):
        path = output / name
        path.write_text(json.dumps(value), encoding="utf-8")
        return path

    def run(*args, status=0):
        return json.loads(call(binary, *args, status=status, timeout=90).stdout)

    def pack(work, name, passed):
        path = output / f"{name}.zip"
        result = run("matrix-pack", work, path)
        assert result["passed"] == passed
        assert run("matrix-verify", path) == result
        return path

    def schedule(action, *work, status=0, stop=False):
        flags = ["--stop-on-error"] if stop else []
        return run(action, "--parallel", 2, "--simulated", *flags, *work, status=status)

    with ExitStack() as stack:
        stations = [Station(), Station()]
        layouts = []
        work = []
        for i, station in enumerate(stations):
            roles = {r: stack.enter_context(endpoint(station, r)) for r in IDS}
            layouts.append(write(f"layout{i}.json", dict(format="moonscpi-bench-layout-v1", roles=roles)))
            part = deepcopy(plan)
            part["boards"] = plan["boards"][3*i:3*i+3]
            part["name"] = f"Station {i}"
            folder = output / f"station-{i}"
            run("matrix-init", write(f"part{i}.json", part), layouts[i], folder)
            work.append(folder)
        first = stations[0]
        # Neither station can cross this barrier when jobs run sequentially.
        barrier = threading.Barrier(2, timeout=8)
        for station in stations:
            station.start_barrier = barrier
        first.probes = [4, 4.73, 4.77, 4.75, 5.1]
        marker = work[0] / "PAUSE"
        marker.touch()
        assert schedule("matrix-run", work[0], status=1)[0]["paused"]
        marker.unlink()
        results = schedule("matrix-resume", *work)
        assert [row["captured"] for row in results] == [45, 45]
        assert all(row["captured"] == 0 for row in schedule("matrix-resume", *work))
        assert all(s.commands.count(("load", "MEAS:POW?")) == 45 for s in stations)
        lots = [pack(work[0], "lot-a", 45)]
        pack(work[1], "station-b", 45)
        with zipfile.ZipFile(lots[0]) as archive:
            import io
            with zipfile.ZipFile(io.BytesIO(archive.read("attempts/1-1.zip"))) as attempt:
                assert len(json.loads(attempt.read("stability.json"))) == 10
        for i, drop in enumerate((25, 36), 1):
            first.drop = drop
            lot = deepcopy(plan)
            lot["boards"] = [dict(id=f"lot{i}-{n}", model="RailBoard", revision="R1") for n in range(3)]
            lot["name"] = f"Lot {i+1}"
            folder = output / f"batch-{i}"
            run("matrix-init", write(f"lot{i}.json", lot), layouts[0], folder)
            schedule("matrix-run", folder)
            lots.append(pack(folder, f"lot-{i+1}", 45))
        pin = hashlib.sha256(lots[0].read_bytes()).hexdigest()
        run("matrix-trend", output / "trend", "--baseline-sha256", pin, *lots)
        report = json.loads((output / "trend/report.json").read_bytes())
        for lot, drop in zip(report["lots"], (20, 25, 36)):
            assert lot["warning"] == (drop != 20)
            assert len(lot["load_regulation"]) == 9
            assert len(lot["metrics"]) == 6 and 85 < lot["points"][0]["efficiency_pct"] < 91
            assert all(math.isclose(r["median_mv"], drop, abs_tol=1e-8)
                       for r in lot["metrics"] if r["metric"] == "drop")
        first.drop = 20
        for drop in (100, 20, 100):
            first.drop = drop
            run("matrix-retest", folder, "lot2-0", "low", 1, "--confirm", "low",
                status=2 if drop == 100 else 0)
        history = pack(folder, "intermittent", 44)
        run("matrix-trend", output / "strict", "--baseline-sha256", pin, "--strict", lots[0], history, status=2)
        last = json.loads((output / "strict/report.json").read_bytes())["lots"][-1]
        assert last["points"][0]["intermittent"] and last["intermittent_rate"] > 0
        faults.append("intermittent")
        first.drop = 20
        unit = deepcopy(plan)
        unit.update(boards=plan["boards"][:1], rounds=1, conditions=plan["conditions"][:1])
        unit_plan = write("single.json", unit)
        shared = [output / "shared-1", output / "shared-2"]
        for job in shared:
            run("matrix-init", unit_plan, layouts[0], job)
        first.commands.clear()
        schedule("matrix-run", *shared)
        requests = first.commands
        identities = [i for i, (_, q) in enumerate(requests) if q == "*IDN?"]
        assert len(identities) == 8 and identities[4] == len(requests) // 2
        first.drop = 100
        recovery = output / "recovery"
        run("matrix-init", unit_plan, layouts[0], recovery)
        schedule("matrix-run", recovery, status=2)
        for drop in (20, 100, 20):
            first.drop = drop
            run("matrix-retest", recovery, "A1", "low", 1, "--confirm", "low",
                status=2 if drop == 100 else 0)
        control = output / "control"
        run("matrix-init", unit_plan, layouts[0], control)
        schedule("matrix-run", control)
        baseline = pack(control, "control", 1)
        restored = pack(recovery, "restored", 1)
        control_pin = hashlib.sha256(baseline.read_bytes()).hexdigest()
        run("matrix-trend", output / "recovery-gate", "--baseline-sha256", control_pin, "--strict",
            baseline, restored, status=2)
        recovered = json.loads((output / "recovery-gate/report.json").read_bytes())["lots"][-1]
        assert recovered["first_pass_rate"] == 0 and recovered["final_pass_rate"] == 1
        assert recovered["intermittent_rate"] == recovered["recovery_rate"] == 1
        assert "unapproved" in call(binary, "matrix-trend", output / "bad-pin", "--baseline-sha256",
                                   "0" * 64, baseline, restored, status=1).stderr
        assert "incomparable" in call(binary, "matrix-trend", output / "bad-plan", "--baseline-sha256",
                                     pin, lots[0], restored, status=1).stderr
        # All overrides are wire replies. Each failure is observed by the actual CLI.
        cases = [(role, "*IDN?", "Wrong,Model,0,0", 1) for role in IDS]
        cases += [("supply", "OUTP?", "0", 1), ("supply", "VOLT:LOW?", 5.25, 1),
                  ("meter", "CONF?", "CURR", 1), ("meter", "RANG?", 100, 1),
                  ("load", "FUNC?", "CV", 1), ("scope", "WAV:FORM?", "WORD", 1),
                  ("supply", "SENS:VOLT?", 3, 1), ("supply", "SENS:VOLT?", "NaN", 1),
                  ("meter", "FETC?", "100,100,100", 2), ("meter", "FETC?", "1,2", 1),
                  ("meter", "FETC?", "1,2,3,4", 1), ("meter", "FETC?", "1,x,3", 1),
                  ("scope", "WAV:DATA?", b"#14\x00\x02\x06\x08\n", 2),
                  ("scope", "WAV:PRE?", "invalid", 1), ("scope", "WAV:DATA?", "bad", 1),
                  ("load", "MEAS:POW?", "invalid", 1), ("load", "MEAS:VOLT?", "NaN", 1),
                  ("load", "MEAS:CURR?", "invalid", 1), ("supply", "MEAS:CURR?", "bad", 1)]
        cases += [(role, query, None, 1) for role, query in
                  [("meter", "FETC?"), ("scope", "WAV:DATA?"), ("load", "MEAS:POW?"), ("supply", "MEAS:VOLT?")]]
        for i, (role, query, reply, expected) in enumerate(cases):
            first.commands.clear()
            first.override = {(role, query): reply}
            target = output / f"fault-{i}"
            run("matrix-init", unit_plan, layouts[0], target)
            row = schedule("matrix-run", target, status=expected, stop=True)[0]
            assert row["captured"] == 1 and row["status"] == expected
            if i < 12:
                assert not any(q in ("MEAS:VOLT?", "FETC?", "WAV:DATA?", "MEAS:POW?") for _, q in first.commands)
            faults.append(f"{role} {query} {reply!r}")
            first.override = {}
            assert schedule("matrix-retest-failed", target)[0]["captured"] == 1

        soak = output / "endurance"
        meter = json.loads(layouts[0].read_bytes())["roles"]["meter"]
        task = write("endurance-plan.json", dict(name="Drift", expected_idn="MoonSCPI,SimDMM,DEMO,1.0",
                     steps=[dict(kind="scalar", name="voltage", query="READ?", unit="V", min=4.9, max=5.1)]))
        first.block.set()
        cmd = [binary, "endurance", task, meter["host"], meter["port"], soak, "86400s", 86400, "--virtual"]
        with subprocess.Popen(list(map(str, cmd)), stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
            try:
                assert first.waiting.wait(8), "endurance checkpoint not reached"
            finally:
                process.kill()
                process.communicate(timeout=5)
        first.block.clear()
        checkpoint = (soak / "segment-0.json").read_bytes()
        result = run("endurance-resume", soak, status=1)
        assert result["cycles"] == 1000 and result["scheduled_ms"] == 86400000
        assert result["failed"] == 3 and result["longest_failure"] == 3 and result["blocked"] == 1
        assert len(list(soak.glob("segment-*.json"))) == 20 and checkpoint == (soak / "segment-0.json").read_bytes()
        assert result["peak_segment_bytes"] < 100000 and result["stored_bytes"] < 2000000
    assert run("endurance-verify", soak, status=1) == result
    damaged = soak / "segment-50.json"
    original = damaged.read_bytes()
    damaged.write_bytes(original+b" ")
    assert "segment chain" in call(binary, "endurance-verify", soak, status=1).stderr
    damaged.write_bytes(original)
    assert run("endurance-verify", soak, status=1) == result
    for folder in [*work, *shared, recovery, control, output / "batch-1", output / "batch-2",
                   *output.glob("fault-*")]:
        shutil.rmtree(folder)
    write("summary.json", dict(normal=90, stations=2, roles=list(IDS), batches=3, faults=faults,
                               endurance=result, baseline_sha256=pin))
    print(f"PASS quality: 90 rounds, 3 lots, 1000 cycles, {len(faults)} fault cases")
