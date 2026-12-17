"""Interrupt real CLI processes and count independent simulated wire requests."""
from contextlib import ExitStack
from pathlib import Path
import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
import threading

from series_checks import PLAN, RULES
from transport_checks import Bench, network, serial


def check_handover(binary, root):
    root.mkdir(parents=True)
    bench = Bench()
    cases = []
    board = json.loads(RULES.read_bytes())["board"]

    def run(*args, code=0, error=None):
        p = subprocess.run([str(binary), *map(str, args)], text=True, encoding="utf8",
                           capture_output=True, timeout=25)
        assert p.returncode == code, (args, p.returncode, p.stderr, p.stdout[:500])
        if error:
            assert error in p.stderr, p.stderr
            return
        return json.loads(p.stdout)

    def initialize(name):
        folder = root / name
        result = run("series-init", ready, pin, RULES, folder)
        assert result["completed_archives"] == 0 and result["next_round"] == 1
        return folder, result["checkpoint"]

    def resume(folder, checkpoint, *flags, **kwargs):
        return run("series-resume", folder, checkpoint, "--confirm", board, *flags, **kwargs)

    with ExitStack() as stack:
        layout = root/"layout.json"
        bindings = {r: stack.enter_context(serial(bench, r, "crlf") if r == "meter"
                                          else network(bench, r, r == "load")) for r in bench.ids}
        layout.write_text(json.dumps(dict(format="moonscpi-bench-layout-v1", roles=bindings)))
        ready = root/"approved.json"
        pin = run("bench-ready", PLAN, layout, ready)["sha256"]
        bench.commands.clear()
        work, start = initialize("work")
        assert run("series-status", work, start)["checkpoint"] == start
        run("series-resume", work, start, "--confirm", "OTHER", code=1, error="board mismatch")
        (work/"PAUSE").touch()
        assert resume(work, start, code=3)["checkpoint"] == start
        (work/"PAUSE").unlink()
        assert not bench.commands
        cases.extend(["init-offline", "check-pin", "wrong-board", "pause-before-first"])
        partial = resume(work, start, "--rounds", 2, code=3)
        assert partial["session_rounds"] == [2] and partial["next_round"] == 3
        assert bench.commands.count(("meter","FETC?")) == 2
        saved = [(work/f"round-{i}.zip").read_bytes() for i in (1,2)]
        current = partial["checkpoint"]
        assert run("series-status", work, current)["checkpoint"] == current
        bench.commands.clear()
        resume(work, start, code=1, error="stale")
        run("series-status",work,start,code=1,error="stale")
        cases.extend(["bounded-slice", "stale-resume", "stale-status"])
        for name, content, error in [
                ("rules.json", RULES.read_bytes()+b" ", "recomputed"),
                ("ready.json", ready.read_bytes()+b" ", "recomputed"),
                ("round-1.zip", saved[1], "chain"),
                ("session-1.json", (work/"session-1.json").read_bytes()+b" ", "session mismatch")]:
            path = work/name
            old = path.read_bytes()
            path.write_bytes(content)
            resume(work, current, code=1, error=error)
            path.write_bytes(old)
            cases.append("tamper-"+name)
        (work/"round-1.zip").unlink()
        resume(work,current,code=1,error="gap")
        (work/"round-1.zip").write_bytes(saved[0])
        (work/"round-2.zip").unlink()
        resume(work,current,code=1,error="stale")
        (work/"round-2.zip").write_bytes(saved[1])
        assert not bench.commands
        cases.extend(["gap", "rollback"])
        # Kill during round three, with all preflight checks already complete.
        entered, release = threading.Event(), threading.Event()

        def hang():
            entered.set()
            release.wait(15)
            return None

        bench.override["supply","MEAS:VOLT? (@1)"] = hang
        task = subprocess.Popen([str(binary),"series-resume",str(work),current,"--confirm",board,
                                 "--timeout-ms","30000"], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            assert entered.wait(8), "third round did not reach measurement"
            resume(work,current,code=1,error="workspace is busy")
            run("series-status",work,code=1,error="workspace is busy")
            assert task.poll() is None
        finally:
            task.kill()
            task.communicate(timeout=6)
            release.set()
            bench.override.clear()
        after = run("series-status",work)
        assert after["session_rounds"] == [2,0] and after["next_round"] == 3
        assert not (work/"round-3.zip").exists()
        cases.extend(["concurrent-writer", "busy-reader", "kill-in-flight", "empty-session"])
        portable = root/"relocated"
        shutil.move(work,portable)
        assert run("series-status",portable,after["checkpoint"]) == after
        (portable/"round-3.zip.part").write_bytes(b"partial")
        bench.commands.clear()

        def pause_after_read():
            (portable/"PAUSE").touch()
            return b"5\n"

        bench.override["supply","MEAS:VOLT? (@1)"] = pause_after_read
        paused = resume(portable,after["checkpoint"],code=3)
        assert paused["session_rounds"] == [2,0,1]
        assert (portable/"round-3.zip.part.interrupted-3").read_bytes()==b"partial"
        (portable/"PAUSE").unlink()
        bench.override.clear()
        final = resume(portable,paused["checkpoint"])
        report = final["report"]
        assert report["session_rounds"] == [2,0,1,2] and report["status"] == 0
        assert bench.commands.count(("meter","FETC?")) == 3
        assert all((portable/f"round-{i}.zip").read_bytes()==saved[i-1] for i in (1,2))
        cases.extend(["relocate", "archive-partial", "pause-at-boundary","resume-only-missing","preserve-committed"])
        bench.commands.clear()
        state = run("series-status",portable)
        assert state["finalized"] and state["report_sha256"] == final["sha256"]
        resume(portable,state["checkpoint"],code=1,error="already finalized")
        report_path = portable/"report.json"
        report_path.rename(portable/"report.json.part")
        assert resume(portable,state["checkpoint"]) == final
        assert not bench.commands
        cases.extend(["no-reopen","restore-final-report"])
        for name, response, code in [("range-change",b"11\r\n",1),("limit",b"4.94,4.94,4.94\r\n",2)]:
            folder, initial = initialize(name)
            first = resume(folder,initial,"--rounds",1,code=3)
            bench.commands.clear()
            bench.override["meter","RANG?" if code==1 else "FETC?"] = response
            result = resume(folder,first["checkpoint"],code=code)
            assert run("series-verify",folder,result["sha256"],code=code) == result
            if code==1:
                assert result["report"]["metrics"] is None and result["report"]["attempted"]==2
                assert ("meter","FETC?") not in bench.commands
            else:
                assert result["report"]["failed_rounds"]==[2,3,4,5]
            cases.append(name)
            bench.override.clear()
    assert run("series-verify",portable,final["sha256"]) == final
    assert hashlib.sha256(report_path.read_bytes()).hexdigest()==final["sha256"]
    cases.append("offline-verify")
    (root/"summary.json").write_text(json.dumps(dict(cases=cases,report_sha256=final["sha256"],
                                                       sessions=report["session_rounds"]),indent=2))
    print("PASS series handover:", len(cases), "scenarios, real process kill, locks and relocated recovery")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        check_handover(Path(sys.argv[1]).resolve(),Path(folder)/"handover")
