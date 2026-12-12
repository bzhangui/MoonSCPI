"""Independent wire fixtures. No model definitions or responses imported from MoonSCPI."""
from contextlib import ExitStack, contextmanager
import ctypes as ct
import itertools
import json
import os
import socketserver
import threading
import time

from quality_checks import EXAMPLE
from visa_bridge import Bridge

MODELS = {
    "supply": ("keysight-e36300", "Keysight Technologies", ["E36311A", "E36312A", "E36313A"]),
    "meter": ("keithley-2000", "KEITHLEY INSTRUMENTS INC.", ["MODEL 2000"]),
    "scope": ("rigol-ds1000z", "RIGOL TECHNOLOGIES", ["DS1054Z", "DS1074Z", "DS1104Z"]),
    "load": ("bk-8600", "B&K Precision", ["8600", "8601", "8602"]),
}
USB = "USB0::0x1234::0x5678::SIM::INSTR"
GPIB = "GPIB0::12::INSTR"
NAMES = itertools.count()


class Bench:
    def __init__(self, index=0):
        self.ids = {r: f"{maker},{models[index % len(models)]},SIM{index},1.0"
                    for r, (_, maker, models) in MODELS.items()}
        self.commands = []
        self.volts = 5
        self.conditions = 0
        self.override = {}

    def reply(self, role, q, ending=b"\n"):
        self.commands.append((role, q))
        if (role, q) in self.override:
            answer = self.override[role, q]
            return answer() if callable(answer) else answer
        if q == "VOLT?":
            self.volts = [4.75, 5, 5.25][self.conditions // 5 % 3]
            self.conditions += 1
        replies = {"supply": {"OUTP?": 1, "SENS:VOLT?": self.volts, "VOLT?": self.volts, "MEAS:VOLT? (@1)": self.volts,
                              "MEAS:CURR? (@1)": 1},
                   "meter": {"CONF?": "VOLT:DC", "RANG?": 10, "READ?": self.volts - .02,
                             "FETC?": ",".join([f"{self.volts - .02:+.6E}"] * 3),
                             "MEAS:VOLT:DC?": 4.98, "MEAS:CURR:DC?": .9, "MEAS:RES?": 100},
                   "load": {"FUNC?": "CC", "MEAS:VOLT?": self.volts - .02,
                            "MEAS:CURR?": .9, "MEAS:POW?": .9 * (self.volts - .02)},
                   "scope": {"WAV:FORM?": "BYTE", ":WAV:PRE?": "0,0,4,1,0.001,0,0,0.01,2,8",
                             ":WAV:DATA?": b"#14\x0a\x0b\x0c\x0d\n"}}
        value = self.ids[role] if q == "*IDN?" else replies[role][q]
        return value if isinstance(value, bytes) else str(value).encode() + ending

    def plan(self, role):
        step = dict(kind="scalar", name="value")
        steps = {"supply": [dict(step, query="MEAS:VOLT?", channel=1)],
                 "meter": [dict(step, query="FETC?", kind="scalar-list", samples=3)],
                 "scope": [dict(step, kind="waveform", preamble=":WAV:PRE?", query=":WAV:DATA?",
                                encoding="u8", unit="V")],
                 "load": [dict(step, query="MEAS:POW?")]}
        return dict(name=role, expected_idn=self.ids[role], profile=MODELS[role][0], steps=steps[role])


@contextmanager
def network(bench, role, visa=False):
    class Peer(socketserver.StreamRequestHandler):
        def handle(self):
            try:
                for raw in self.rfile:
                    data = bench.reply(role, raw.decode().rstrip("\n"))
                    if not data:
                        break
                    self.wfile.write(data)
            except OSError:
                pass

    @contextmanager
    def session():
        yield lambda q: bench.reply(role, q)

    resource = GPIB if role in ("meter", "load") else USB
    service = Bridge(0, {resource: session}) if visa else socketserver.ThreadingTCPServer(("127.0.0.1", 0), Peer)
    service.daemon_threads = True
    with service:
        thread = threading.Thread(target=service.serve_forever, args=(.02,), daemon=True)
        thread.start()
        try:
            ep = dict(host="127.0.0.1", port=service.server_address[1])
            if visa:
                ep.update(transport="visa", resource=resource)
            yield ep
        finally:
            service.shutdown()
            thread.join()


@contextmanager
def serial(bench, role, term="lf"):
    ending = {"cr": b"\r", "crlf": b"\r\n", "lf": b"\n"}[term]
    stop = threading.Event()
    errors = []

    def serve(read, write):
        buf = b""
        while not stop.is_set():
            part = read()
            if part is None:
                return
            buf += part
            if ending in buf:
                raw, buf = buf.split(ending, 1)
                data = bench.reply(role, raw.decode("ascii"), ending)
                if data:
                    write(data[:1])
                    time.sleep(.0005)
                    write(data[1:])

    if os.name == "nt":
        k = ct.WinDLL("kernel32", use_last_error=True)
        k.CreateNamedPipeW.restype = ct.c_void_p
        device = "pipe\\moonscpi-" + str((os.getpid() * 53 + next(NAMES)) % 1000000)
        path = "\\\\.\\" + device
        ready = threading.Event()

        def loop():
            while not stop.is_set():
                h = ct.c_void_p(k.CreateNamedPipeW(path, 3, 0, 1, 8192, 8192, 0, None))
                assert h.value != ct.c_void_p(-1).value
                ready.set()
                try:
                    if not k.ConnectNamedPipe(h, None) and ct.get_last_error() != 535:
                        continue

                    def read():
                        buf, count = ct.create_string_buffer(512), ct.c_ulong()
                        if k.ReadFile(h, buf, 512, ct.byref(count), None):
                            return buf.raw[:count.value]

                    def write(data):
                        k.WriteFile(h, data, len(data), ct.byref(ct.c_ulong()), None)
                    serve(read, write)
                finally:
                    k.DisconnectNamedPipe(h)
                    k.CloseHandle(h)

        def finish():
            try:
                open(path, "rb+", buffering=0).close()
            except OSError:
                pass
    else:
        import pty
        import select
        import tty
        master, slave = pty.openpty()
        tty.setraw(slave)
        device = os.ttyname(slave)

        def loop():
            serve(lambda: os.read(master, 512) if select.select([master], [], [], .02)[0] else b"",
                  lambda data: os.write(master, data))

        def finish():
            pass

    def worker():
        try:
            loop()
        except Exception as error:
            errors.append(error)
    thread = threading.Thread(target=worker, daemon=True)
    thread.start()
    if os.name == "nt":
        assert ready.wait(3)
    try:
        yield dict(transport="serial", device=device, baud_rate=115200, terminator=term)
    finally:
        stop.set()
        finish()
        thread.join(3)
        if os.name != "nt":
            os.close(master)
            os.close(slave)
        assert not thread.is_alive() and not errors, errors


def check_transport(binary, root, call):
    root.mkdir(parents=True)
    print("Mixed transport audit", root, flush=True)

    def write(name, item):
        file = root / (name + ".json")
        file.write_text(json.dumps(item, indent=2), encoding="utf8")
        return file

    def run(*args, status=0):
        return json.loads(call(binary, *args, status=status, timeout=240).stdout)

    def acquire(plan, ep, *flags, status=0):
        return run("instrument-run", write("plan", plan), write("endpoint", ep), *flags, status=status)

    listing = run("instrument-list")
    checks = []
    for role, (family, brand, models) in MODELS.items():
        assert listing[family] == [brand, *models]
        for index, model in enumerate(models):
            b = Bench(index)
            plan = b.plan(role)
            expected = {"supply": [5], "meter": [4.98]*3, "load": [4.482], "scope": [0, .01, .02, .03]}[role]
            reference = None
            for name, service in [("tcp", network(b, role)), ("visa", network(b, role, True)),
                                  ("serial-cr", serial(b, role, "cr")), ("serial-crlf", serial(b, role, "crlf")),
                                  ("serial-lf", serial(b, role))]:
                with service as ep:
                    preview = run("instrument-check", write("plan", plan), write("endpoint", ep))
                    before = len(b.commands)
                    assert run("instrument-probe", root / "endpoint.json")["idn"] == b.ids[role]
                    result = acquire(plan, ep)
                    report = result["report"]
                    assert report["status"] == 0 and report["identity"] == b.ids[role]
                    assert [round(r["value"], 6) for r in report["readings"]] == expected, report
                    assert not reference or reference == report
                    reference = report
                    commands = [q for _, q in b.commands[before:]]
                    assert commands == ["*IDN?"] + [r["query"] for r in preview["requests"]]
                    assert len(result["attempts"][0]["query_ms"]) == len(commands) - 1
                    if name == "tcp":
                        for offline in ("mock", "replay"):
                            replay = acquire(plan, dict(transport=offline, trace=result["trace"]))
                            assert replay["report"] == report
                    checks.append(dict(model=model, transport=name, commands=commands, result=result))
    write("transcripts", checks)
    print("PASS profiles", len(checks))
    work = []
    cycles = []
    with ExitStack() as stack:
        for i in range(3):
            b = Bench(i)
            layout = {r: stack.enter_context(serial(b, r, ["lf", "cr", "crlf"][i]) if r == "meter"
                                            else network(b, r, r == "load" or r == "scope" and i == 1))
                      for r in MODELS}
            source = json.loads(EXAMPLE.read_bytes())
            source["boards"] = [dict(id=f"S{i}B{n}", model="RailBoard", revision="R1") for n in range(3)]
            for condition in source["conditions"]:
                roles = condition["plan"]["roles"]
                for role, config in roles.items():
                    config.update(profile=MODELS[role][0], expected_idn=b.ids[role])
                roles["supply"]["configuration_checks"][1]["query"] = "VOLT?"
                for step in roles["supply"]["steps"]:
                    step["channel"] = 1
                roles["meter"]["steps"][0]["unit"] = "V"
                roles["scope"]["steps"][0].update(preamble=":WAV:PRE?", query=":WAV:DATA?")
            folder = root / f"station{i}"
            run("matrix-init", write(f"part{i}", source),
                write(f"layout{i}", dict(format="moonscpi-bench-layout-v1", roles=layout)), folder)
            work.append(folder)
        rows = run("matrix-run", "--parallel", 3, "--simulated", *work)
        assert [r["captured"] for r in rows] == [45]*3, rows
        for i, folder in enumerate(work):
            archive = root / f"proof{i}.zip"
            verdict = run("matrix-pack", folder, archive)
            assert verdict["passed"] == 45 and run("matrix-verify", archive) == verdict
        print("PASS 135 mixed rounds")
    for name in ("tcp", "visa", "serial"):
        b = Bench()
        with (serial(b, "meter") if name == "serial" else network(b, "meter", name == "visa")) as ep:
            folder = root / name
            result = run("endurance-endpoint", write("meter", b.plan("meter")), write(name+"-port", ep),
                         folder, 1000, 1, "--virtual")
            assert result["cycles"] == 1000 and not result["failed"] and not result["blocked"]
            assert result == run("endurance-verify", folder)
            assert b.commands == [("meter", "*IDN?"), ("meter", "FETC?")] * 1000
            print("PASS 1000", name)
            cycles.append(result)
    faults = fault_cases(run, write, acquire, binary, call)
    assert len(set(faults)) >= 35
    summary = dict(normal=sum(r["captured"] for r in rows), stations=3, boards=9, cycles=cycles,
                   serial="Win32 named pipe" if os.name == "nt" else "Linux PTY", faults=faults,
                   models=listing, transports=len(checks), exchanges=sum(len(row["commands"]) for row in checks))
    write("summary", summary)
    print("PASS mixed transport: 135 rounds, 3000 cycles,", len(faults), "fault cases")


def fault_cases(run, write, acquire, binary, call):
    faults = {}

    def failure(name, result, reason):
        why = result["report"]["failure"]
        assert why and reason.lower() in why.lower(), (name, result)
        faults[name] = why

    for role in MODELS:
        b = Bench()
        plan = b.plan(role)
        query = {"meter": "FETC?", "scope": ":WAV:DATA?", "supply": "MEAS:VOLT? (@1)", "load": "MEAS:POW?"}[role]
        maker, model, serialno, fw = b.ids[role].split(",")
        with network(b, role) as ep:
            for tag, response in [("maker", f"OTHER,{model},{serialno},{fw}"),
                                  ("model", f"{maker},{model}X,{serialno},{fw}"),
                                  ("swapped", f"{maker},{model},NEW,{fw}"),
                                  ("serial-missing", f"{maker},{model},,{fw}")]:
                b.override[role, "*IDN?"] = (response + "\n").encode()
                b.commands.clear()
                failure(role + "-" + tag, acquire(plan, ep, status=1), "identification")
                assert b.commands == [(role, "*IDN?")]
            b.override.clear()
            for tag, response, reason in [
                    ("disconnect", None, "stage=read"),
                    ("truncated", b"#14\x00" if role == "scope" else b"1.23", "received_bytes=4"),
                    ("late", lambda: time.sleep(.4), "TimeoutError"),
                    ("invalid", b"#x" if role == "scope" else b"\xff\n", "stage=decode")]:
                b.override[role, query] = response
                failure(role + "-" + tag, acquire(plan, ep, "--timeout-ms", 180, status=1), reason)
    b = Bench()
    plan = b.plan("load")
    with network(b, "load", True) as ep:
        failure("visa-unknown-resource", acquire(plan, dict(ep, resource=USB), status=1), "VISA resource rejected")
        b.override["load", "MEAS:POW?"] = None
        failure("visa-lost-reply", acquire(plan, ep, status=1), "stage=read")
    b.override.clear()
    with serial(b, "load") as ep:
        failure("serial-wrong-ending", acquire(plan, dict(ep, terminator="cr"), "--timeout-ms", 150, status=1), "TimeoutError")
    with serial(b, "load") as ep:
        b.override["load", "MEAS:POW?"] = b"4.4"
        failure("serial-partial", acquire(plan, ep, "--timeout-ms", 250, status=1), "received_bytes=3")
    b.override.clear()
    with network(b, "load") as ep:
        plan["configuration_checks"] = [dict(name="mode", query="FUNC?", equals="CC")]
        replies = iter([None, b"4.482\n"])
        b.override["load", "MEAS:POW?"] = lambda: next(replies)
        b.commands.clear()
        ok = acquire(plan, ep, "--retries", 1)
        assert len(ok["attempts"]) == 2 and ok["attempts"][0]["failure"]
        assert b.commands == [("load", q) for q in ("*IDN?", "FUNC?", "MEAS:POW?")] * 2
        faults["recovered"] = ok["attempts"]
        b.override["load", "MEAS:POW?"] = None
        exhausted = acquire(plan, ep, "--retries", 2, status=1)
        assert len(exhausted["attempts"]) == 3
        failure("exhausted", exhausted, "stage=read")
        for tag, query, value, reason in [("changed-device", "*IDN?", b"B&K Precision,8600,SWAP,1.0\n", "identification"),
                                          ("changed-mode", "FUNC?", b"CV\n", "mode")]:
            replies = iter([b.ids["load"].encode()+b"\n" if query=="*IDN?" else b"CC\n", value])
            b.override["load", query] = lambda: next(replies)
            b.commands.clear()
            result = acquire(plan, ep, "--retries", 2, status=1)
            assert len(result["attempts"]) == 2 and b.commands.count(("load", "MEAS:POW?")) == 1
            failure(tag, result, reason)
            del b.override["load", query]
        rejected = call(binary, "instrument-run", write("unsafe", b.plan("meter")), write("endpoint", ep),
                        "--retries", 1, status=1)
        assert "repeatable queries" in rejected.stderr
        faults["retry-buffer-rejected"] = rejected.stderr
    write("faults", faults)
    return list(faults)
