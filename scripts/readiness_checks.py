"""Black-box commissioning and drift checks with no physical instruments."""
from contextlib import ExitStack
from pathlib import Path
import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
import time

from transport_checks import Bench, network, serial

PLAN = Path(__file__).resolve().parents[1] / "examples/readiness.json"


def check_ready(binary, root):
    root.mkdir(parents=True)
    checks = []
    bench = Bench()
    allowed = {"*IDN?", "OUTP?", "CONF?", "RANG?", "WAV:FORM?", "FUNC?"}

    def run(*args, status=0, error=None):
        result = subprocess.run([str(binary), *map(str, args)], capture_output=True,
                                text=True, encoding="utf8", timeout=20)
        assert result.returncode == status, (args, result.returncode, result.stderr, result.stdout[:700])
        if error:
            assert error in result.stderr, result.stderr
            return
        return json.loads(result.stdout)

    def audit(name, status=0):
        file = root / (name + ".json")
        bench.commands.clear()
        row = run("bench-ready", PLAN, layout, file, "--timeout-ms", 600, status=status)
        assert all(q in allowed for _, q in bench.commands), bench.commands
        assert row["ready"] == (status == 0)
        assert row["sha256"] == hashlib.sha256(file.read_bytes()).hexdigest()
        assert run("ready-verify", file, row["sha256"], status=status) == row
        checks.append(name)
        return file, row["sha256"]

    with ExitStack() as stack:
        bindings = {r: stack.enter_context(serial(bench, r, "crlf") if r == "meter"
                                         else network(bench, r, r == "load")) for r in bench.ids}
        layout = root / "layout.json"
        layout.write_text(json.dumps(dict(format="moonscpi-bench-layout-v1", roles=bindings)))
        base = audit("nominal")
        assert len(bench.commands) == 9
        bench.commands.clear()
        run("bench-ready", PLAN, layout, base[0], status=1, error="expected new")
        run("ready-run", base[0], "0"*64, root / "bad.zip", status=1, error="SHA-256 mismatch")
        assert not bench.commands
        checks.extend(["no-overwrite", "wrong-pin"])
        for name in ("unapproved-query", "prefix-only"):
            source = json.loads(PLAN.read_bytes())
            load = source["roles"]["load"]
            if name == "unapproved-query":
                load["configuration_checks"][0]["query"] = "READ?"
            else:
                load.pop("expected_idn")
            bad = root / (name + ".json")
            bad.write_text(json.dumps(source))
            run("bench-ready", bad, layout, root / "invalid.json", status=1,
                error="unsupported readiness query" if name == "unapproved-query" else "requires expected_idn")
            assert not bench.commands
            checks.append(name)
        bench.override["meter", "RANG?"] = b"1.0E1\r\n"
        equivalent = audit("numeric-equivalence")
        assert not run("ready-diff", *base, *equivalent)["changes"]
        good = root / "pass.zip"
        actual = run("ready-run", *base, good)
        assert actual["acquisition"]["report"]["status"] == 0
        checks.append("approved-acquisition")
        bench.override["meter", "RANG?"] = b"11\r\n"
        changed = audit("in-range-drift")
        diff = run("ready-diff", *base, *changed, status=2)
        assert diff["changes"] == [dict(role="meter", field="range", before=10, after=11)]
        bench.commands.clear()
        blocked = run("ready-run", *base, root / "blocked.zip", status=1)
        assert "readiness drift: range" in str(blocked)
        assert all(q in allowed | {"SENS:VOLT?"} for _, q in bench.commands), bench.commands
        checks.append("barrier")
        run("ready-confirm", *changed, good, status=1, error="readiness drift")
        checks.append("historical-drift")
        bench.override.clear()
        for name, role, q, reply in [
                ("wrong-identity", "supply", "*IDN?", b"Keysight Technologies,E36311A,OTHER,1.0\n"),
                ("wrong-format", "scope", "WAV:FORM?", b"WORD\n"),
                ("visa-disconnect", "load", "FUNC?", None),
                ("serial-out-of-range", "meter", "RANG?", b"12\r\n"),
                ("invalid-numeric", "meter", "RANG?", b"NaN\r\n"),
                ("deadline", "scope", "WAV:FORM?", lambda: time.sleep(1))]:
            bench.override[role, q] = reply
            rejected = audit(name, 1)
            state = run("ready-diff", *base, *rejected, status=1)["current"]["roles"]
            assert [key for key, row in state.items() if not row["ready"]] == [role]
            if name == "deadline":
                assert "TimeoutError" in state[role]["failure"]
            bench.commands.clear()
            run("ready-run", *rejected, root / "refused.zip", status=1, error="failed checks")
            assert not bench.commands
            bench.override.clear()
    # All servers are closed. Neither verification command can contact a device.
    moved = root / "offline"
    moved.mkdir()
    shutil.copy2(base[0], moved)
    shutil.copy2(good, moved)
    assert run("ready-confirm", moved/base[0].name, base[1], moved/good.name) == actual
    checks.append("offline-confirm")
    modified = json.loads(base[0].read_bytes())
    modified["traces"]["meter"]["exchanges"].pop()
    corrupt = root / "corrupt.json"
    corrupt.write_text(json.dumps(modified))
    run("ready-verify", corrupt, base[1], status=1, error="SHA-256 mismatch")
    run("ready-verify", corrupt, hashlib.sha256(corrupt.read_bytes()).hexdigest(),
        status=1, error="incorrect readiness query count")
    checks.extend(["tampered", "incomplete-trace"])
    (root / "summary.json").write_text(json.dumps(dict(cases=checks, sha256=base[1], diff=diff), indent=2))
    print("PASS readiness:", len(checks), "cases, no measurement during audit, pinned offline comparison")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as scratch:
        check_ready(Path(sys.argv[1]).resolve(), Path(scratch)/"readiness")
