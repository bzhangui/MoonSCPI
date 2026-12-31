"""Inspect the package and exercise its public API and CLI from a cold Moon cache."""

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--registry", action="store_true", help="install the manifest version from Mooncakes")
    parser.add_argument("--evidence", type=Path, help="record successful package and consumer verification")
    args = parser.parse_args()
    compiler = shutil.which("moon")
    if compiler is None:
        raise RuntimeError("moon is required")
    version = re.search(r'^version = "([^"]+)"', (ROOT / "moon.mod").read_text(), re.M)[1]
    with tempfile.TemporaryDirectory(prefix="moonscpi-package-") as directory:
        scratch = Path(directory)
        source = scratch / "source"
        consumer = scratch / "consumer"
        consumer.mkdir()

        env = os.environ.copy()
        env.setdefault("MOON_TOOLCHAIN_ROOT", str(Path(compiler).resolve().parent.parent))
        env["MOON_HOME"] = str(scratch / "moon-home")
        if args.registry:
            install_from = f"bzhangui/moonscpi/cmd/moonscpi@{version}"
            integration = ROOT / "scripts" / "integration.py"
            artifacts = ROOT / "_build" / "registry-demo"
            if args.evidence:
                metadata = json.loads(subprocess.check_output(
                    [compiler, "view", f"bzhangui/moonscpi@{version}", "--json"],
                    cwd=consumer, env=env, timeout=180,
                ))["result"]
                assert metadata["version"] == version and not metadata["yanked"]
                delivery = {"origin": "mooncakes", "registry_sha256": metadata["metadata"]["checksum"]}
        else:
            delivery = inspect_archive(compiler, version, source, bind_commit=args.evidence is not None)
            (scratch / "moon.work").write_text('members = ["consumer", "source"]\n', encoding="utf-8")
            install_from = "../source/cmd/moonscpi"
            integration = source / "scripts" / "integration.py"
            artifacts = ROOT / "_build" / "installed-demo"
        (consumer / "moon.mod").write_text(
            f'name = "smoke/consumer"\nimport {{ "bzhangui/moonscpi@{version}", }}\n',
            encoding="utf-8",
        )
        (consumer / "moon.pkg").write_text('import { "bzhangui/moonscpi" @scpi, }\n', encoding="utf-8")
        (consumer / "consumer.mbt").write_text('''///|
pub fn decodes_voltage() -> Bool raise @scpi.ScpiError {
  @scpi.decode(Text, b"4.98\\n"[:]) is Line("4.98")
}
''', encoding="utf-8")
        (consumer / "consumer_wbtest.mbt").write_text('''///|
test "decode a recorded instrument response across package boundary" {
  assert_true(decodes_voltage())
}

///|
test "compile and run a consumer-authored two-channel SCPI plan" {
  let plan_json =
    #|{"name":"external supply","profile":"keysight-e36300","steps":[{"kind":"scalar","name":"ch1_v","channel":1,"query":"MEAS:VOLT?","min":4.95,"max":5.05},{"kind":"scalar","name":"ch3_i","channel":3,"query":"MEAS:CURR?","min":0,"max":0.5}]}
  let plan = @scpi.Plan::parse(plan_json)
  let requests = plan.requests()
  assert_eq(requests.map(request => request.query), ["*IDN?", "MEAS:VOLT? (@1)", "MEAS:CURR? (@3)"])
  let baseline : @scpi.Trace = {
    exchanges: [
      { request: requests[0], bytes: b"Keysight Technologies,E36313A,EXTERNAL,1.0\\r\\n" },
      { request: requests[1], bytes: b"5.01\\n" },
      { request: requests[2], bytes: b"0.25\\n" },
    ],
    failure: None,
  }
  let normal = plan.evaluate(@scpi.Trace::parse(baseline.to_json().stringify()[:]))
  assert_eq(normal.status(), 0)
  assert_eq(normal.readings[0].unit, "V")
  assert_eq(normal.readings[1].unit, "A")
  baseline.exchanges[2] = { request: requests[2], bytes: b"0.70\\n" }
  let high = plan.evaluate(baseline)
  assert_eq(high.status(), 2)
  let limits = @scpi.Tolerances::parse("{\\"V\\":0.02,\\"A\\":0.01}")
  let diff = plan.compare_readings(plan, normal.readings[:], high.readings[:], limits)
  assert_eq(diff.verdict_changes, 1)
  assert_eq(diff.beyond_tolerance, 1)
  baseline.exchanges[2] = { request: requests[2], bytes: b"0.70" }
  let truncated = plan.evaluate(baseline)
  assert_eq(truncated.status(), 1)
  assert_eq(truncated.readings.length(), 1)
}

///|
test "inspect and evaluate a consumer-authored buffered meter plan" {
  let plan_text =
    #|{"name":"consumer meter","expected_idn":"LAB,METER,10,1.0","steps":[{"kind":"scalar-list","name":"voltage","query":"FETC?","samples":2,"unit":"V","max":5.1}]}
  let plan = @scpi.Plan::parse(plan_text)
  let requests = plan.requests()
  assert_eq(requests.map(request => request.query), ["*IDN?", "FETC?"])
  assert_true(plan.describe_requests().stringify().contains("LAB,METER,10,1.0"))
  let trace : @scpi.Trace = {
    exchanges: [
      { request: requests[0], bytes: b"LAB,METER,10,1.0\\r\\n" },
      { request: requests[1], bytes: b"5.0,5.2\\r\\n" },
    ],
    failure: None,
  }
  let report = plan.evaluate(trace)
  assert_eq(report.status(), 2)
  assert_eq(report.readings.map(reading => reading.value), [5.0, 5.2])
  trace.exchanges[0] = { request: requests[0], bytes: b"LAB,METER,11,1.0\\n" }
  assert_eq(plan.evaluate(trace).readings.length(), 0)
}

///|
test "compiled consumer runs configuration checks before measurement" {
  let source =
    #|{"name":"external configuration","expected_idn":"LAB,METER,10,1.0","configuration_checks":[{"name":"range","query":"RANG?","min":9,"max":11}],"session_timeout_ms":2000,"steps":[{"kind":"scalar","name":"v","query":"READ?","unit":"V","timeout_ms":800}]}
  let plan = @scpi.Plan::parse(source)
  let requests = plan.requests()
  assert_eq(requests.map(req => req.query), ["*IDN?", "RANG?", "READ?"])
  assert_eq(plan.session_timeout_ms(), Some(2000))
  let trace : @scpi.Trace = {
    exchanges: [
      { request: requests[0], bytes: b"LAB,METER,10,1.0\\n" },
      { request: requests[1], bytes: b"10\\n" },
      { request: requests[2], bytes: b"5.0\\n" },
    ],
    failure: None,
  }
  let baseline = plan.evaluate(trace)
  assert_eq(baseline.status(), 0)
  trace.exchanges[1] = { request: requests[1], bytes: b"11\\n" }
  assert_eq(baseline.configuration_issue(plan.evaluate(trace)), Some(("configuration_changed", ["range"])))
  trace.exchanges[1] = { request: requests[1], bytes: b"100\\n" }
  let rejected = plan.evaluate(trace)
  assert_eq(rejected.status(), 1)
  assert_eq(rejected.readings.length(), 0)
}

///|
test "consumer calculates voltage drop from two instrument roles" {
  let source =
    #|{"format":"moonscpi-bench-plan-v1","name":"external","max_window_ms":100,"roles":{"supply":{"name":"s","expected_idn":"LAB,PSU,1,1","steps":[{"kind":"scalar","name":"v","query":"READ?","unit":"V"}]},"meter":{"name":"m","expected_idn":"LAB,DMM,1,1","steps":[{"kind":"scalar","name":"v","query":"READ?","unit":"mV"}]}},"metrics":[{"name":"drop","kind":"voltage-drop","supply":{"role":"supply","step":"v"},"load":{"role":"meter","step":"v"},"max_mv":50,"tolerance_mv":10}]}
  let plan = @scpi.BenchPlan::parse(source)
  let replies = [(b"LAB,PSU,1,1\\n", b"5.0\\n"), (b"LAB,DMM,1,1\\n", b"4980\\n")]
  let captures : Array[@scpi.BenchCapture] = plan.roles.mapi((index, role) => {
    let requests = role.plan.requests()
    {
      role: role.name,
      trace: { exchanges: [
        { request: requests[0], bytes: replies[index].0 },
        { request: requests[1], bytes: replies[index].1 },
      ], failure: None },
      window: Some({ started_ms: 10L, finished_ms: 40L }),
    }
  })
  let report = plan.evaluate(captures)
  assert_eq(report.status, 0)
  assert_true((report.measurements[0].value_mv.unwrap() - 20.0).abs() < 0.000001)
}
''', encoding="utf-8")
        matrix = json.loads((ROOT / "examples" / "matrix-5v.json").read_bytes())
        matrix_text = json.dumps(matrix, separators=(",", ":"))
        with (consumer / "consumer_wbtest.mbt").open("a", encoding="utf-8") as tests:
            tests.write(f"""
///|
test "compile a matrix and keep empty points pending across package boundary" {{
  let matrix_json =
    #|{matrix_text}
  let plan = @scpi.MatrixPlan::parse(matrix_json)
  assert_eq(plan.points.length(), 18)
  assert_eq(plan.find("A02", "high", 3), Some(17))
  assert_eq(plan.find("A03", "high", 3), None)
  let summary = plan.summarize(plan.points.map(_ => None))
  assert_eq(summary.status, 1)
  assert_eq(summary.missing, 18)
  assert_eq(summary.statistics.length(), 12)
}}
""")
        with (consumer / "consumer_wbtest.mbt").open("a", encoding="utf-8") as tests:
            tests.write("""
///|
test "quality history across the package boundary" {
  let quality = @scpi.analyze_attempts([2,0,2,0])
  assert_true(quality.intermittent && quality.recovered)
  assert_eq(quality.transitions, 3)
}

///|
test "serial endpoint and profile in external consumer" {
  let serial_text =
    #|{"transport":"serial","device":"COM12","baud_rate":115200}
  let ep = @scpi.Endpoint::parse(serial_text)
  assert_eq(ep.key(), "serial:COM12")
  let load_text =
    #|{"name":"load","profile":"bk-8600","expected_idn":"B&K Precision,8601,123,1","steps":[{"kind":"scalar","name":"p","query":"MEAS:POW?"}]}
  let plan = @scpi.Plan::parse(load_text)
  plan.check_endpoint(ep)
  assert_true(plan.retry_safe())
}

///|
test "commissioning prefix across the public package boundary" {
  let source =
    #|{"name":"supply","expected_idn":"A,B,C,D","steps":[{"kind":"scalar","name":"v","query":"MEAS:VOLT?"}]}
  let p = @scpi.Plan::parse(source)
  assert_eq(p.readiness_queries(), ["*IDN?"])
  let result = p.readiness({exchanges:[{request:p.requests()[0],bytes:b"A,B,C,D\\n"}],failure:None})
  assert_true(result.failure is None)
}

///|
test "series statistics from an external package" {
  let stats = @scpi.series_statistics([20.0, 21.0, 22.0][:])
  assert_eq(stats.stddev_mv, 1.0)
  assert_eq(stats.drift_mv, 2.0)
}

///|
test "compare an independent reference check with a suspect board" {
  let rule = @scpi.ScreenLimits::parse(Json::object(Map([
    ("target_mv", Json(20)), ("max_bias_mv", Json(2)), ("max_shift_mv", Json(1)),
    ("max_mean_delta_mv", Json(2)), ("max_peak_delta_mv", Json(3)), ("max_noise_increase_mv", Json(1)),
  ])))
  let reference = rule.reference([20.0,20.0],[20.0,20.0])
  let delta = reference.compare([16.0,16.0])
  assert_eq(delta.failed, ["mean","peak"])
  assert_eq(delta.peak_delta_mv, -4.0)
}

///|
test "a short final section closes on the final reference" {
  let windows = @scpi.screen_windows(7, 2)
  assert_eq(windows.length(), 4)
  assert_eq(windows[3].first_sample, 7)
  assert_eq(windows[3].closing, 11)
}

///|
test "cumulative change is checked separately from the last step" {
  let rule = @scpi.ScreenLimits::parse(Json::object(Map([
    ("target_mv", Json(20)), ("max_bias_mv", Json(2)), ("max_shift_mv", Json(1)),
    ("max_mean_delta_mv", Json(2)), ("max_peak_delta_mv", Json(3)), ("max_noise_increase_mv", Json(1)),
  ])))
  let check = rule.interval([20.0,20.0], [21.0,21.0], [22.0,22.0])
  assert_true(check.hold && check.anchor_failed && !check.pair.shifted)
}

///|
test "a repeat does not erase prior review and hold findings" {
  let tasks = @scpi.retest_queue(["B","A","B","A"], ["REVIEW","HOLD","HOLD","PASS"])
  assert_eq(tasks.length(), 2)
  assert_eq(tasks[0].held_slots,[3])
  assert_eq(tasks[0].outcome("PASS"), "PASS_AFTER_REVIEW")
  assert_eq(tasks[1].outcome("REVIEW"), "NEW_REVIEW")
}

///|
test "empty queue for a clean lot" {
  assert_true(@scpi.retest_queue(["A"], ["PASS"]).is_empty())
}

///|
test "lot confirmation includes position for repeated boards" {
  let order = @scpi.lot_order("G", ["A","B","A"], 2)
  assert_eq(order.length(),6)
  order[4].confirm("sample-3","A")
  let wrong = Ok(order[4].confirm("sample-1","A")) catch {e => Err(e)}
  assert_true(wrong is Err(_))
}

///|
test "lot distinguishes recovery and bench stop" {
  let active = @scpi.lot_progress(6,3,1,Some(2))
  assert_eq(active.next_round,Some(3))
  assert_eq(active.remaining_rounds,13)
  assert_eq(@scpi.lot_progress(6,3,1,Some(2),blocked=true).action, "FINALIZE")
  assert_eq(@scpi.lot_progress(6,3,6,None,stopped=true).action, "STOP")
}

///|
test "recover each original occurrence even when barcodes repeat" {
  let rows = @scpi.recovery_queue(["A","B","A","A"],["PASS","REVIEW","HOLD","UNTESTED"])
  assert_eq(rows.map(r => r.recovery_sample), [None,Some(1),Some(2),Some(3)])
  assert_eq(rows[0].resolve(None),"PASS")
  assert_eq(rows[2].resolve(Some("REVIEW")),"REVIEW")
}

///|
test "a second interruption cannot clear an open position" {
  let rows = @scpi.recovery_queue(["A","B","C"],["PENDING","FAILED","UNTESTED"])
  assert_eq(rows[0].resolve(Some("FAILED")),"HOLD")
  assert_eq(rows[1].resolve(Some("PASS")),"PASS")
  let bad = Ok(rows[2].resolve(None)) catch {e=>Err(e)}
  assert_true(bad is Err(_))
}

///|
test "public history preserves the original slot across two stops" {
  let source = @scpi.recovery_queue(["X","Y","X"],["PASS","HOLD","UNTESTED"])
  let child = @scpi.recovery_queue(["Y","X"],["PASS","FAILED"])
  let rows = @scpi.recovery_history([source, child, @scpi.recovery_queue(["X"],["REVIEW"])])
  assert_eq(rows[2].slots,[3,2,1])
  assert_eq(rows[2].decision,"REVIEW")
  assert_eq(rows[2].next_sample,None)
}

///|
test "a missing recovery occurrence is not a shorter valid plan" {
  let source = @scpi.recovery_queue(["D","D"],["PENDING","FAILED"])
  let one = @scpi.recovery_queue(["D"],["PASS"])
  let r = Ok(@scpi.recovery_history([source,one])) catch {e=>Err(e)}
  assert_true(r is Err(_))
}

///|
fn diagnostic_limits() -> @scpi.ScreenLimits raise {
  let cfg : Json = {
    "target_mv": 20, "max_bias_mv": 1, "max_shift_mv": 1,
    "max_mean_delta_mv": 2, "max_peak_delta_mv": 3, "max_noise_increase_mv": 1,
  }
  @scpi.ScreenLimits::parse(cfg)
}

///|
test "diagnose a pass near the boundary and find a peak" {
  let r = diagnostic_limits().reference([20.0,20.0], [20.0,20.0])
  assert_eq(r.margins([18.0,18.0])[0].level, "WATCH")
  let peak = r.margins([20.0,16.0])[1]
  assert_eq(peak.peak_round, Some(2))
  assert_eq(peak.delta_mv, -4.0)
  assert_eq(peak.remaining_mv, -1.0)
}

///|
test "do not calculate margins on a shifted reference" {
  let r = diagnostic_limits().reference([19.0,19.0], [21.0,21.0])
  let result = Ok(r.margins([20.0,20.0])) catch {e=>Err(e)}
  assert_true(result is Err(_))
}

///|
test "confirmation tasks retain repeated boards and prioritize reviews" {
  let q = @scpi.confirmation_queue(["B","A","B"], ["WATCH","PASS","REVIEW"],include_watch=true)
  assert_eq(q.map(t=>t.original_sample), [3,1])
  assert_eq(q[0].outcome("WATCH"),"WATCH_AFTER_REVIEW")
  assert_eq(q[1].outcome("REVIEW"),"NEW_REVIEW")
}

///|
test "stopped positions cannot enter a confirmation queue" {
  let result = Ok(@scpi.confirmation_queue(["B"], ["HOLD"])) catch { e => Err(e) }
  assert_true(result is Err(_))
}

///|
test "only unresolved confirmation positions resume" {
  let q = @scpi.confirmation_queue(["A","A","A"], ["WATCH","REVIEW","WATCH"],include_watch=true)
  let trail = @scpi.confirmation_history(q[:],[["REVIEW","HOLD","UNTESTED"],["WATCH","PASS"]])
  assert_eq(trail.map(h=>h.outcome),["REVIEW_AGAIN","WATCH_AGAIN","WATCH_CLEARED"])
  assert_eq(trail[1].slots,[2,1])
}

///|
test "cannot discard a confirmed review after a stop" {
  let q = @scpi.confirmation_queue(["A","B"], ["REVIEW","REVIEW"])
  let r = Ok(@scpi.confirmation_history(q[:],[["REVIEW","FAILED"],["PASS","PASS"]])) catch {e=>Err(e)}
  assert_true(r is Err(_))
}

///|
test "handover counts retain interrupted sessions" {
  assert_eq(@scpi.series_segments(5, 5, [1,3,3,4]), [2,0,1,2])
}
""")
        # Exercise the numeric boundaries through the installed public API.
        for suite in ("waveform_limits", "precision", "nested_limits", "judge_boundary"):
            cases = (ROOT / f"{suite}_test.mbt").read_text(encoding="utf-8")
            (consumer / f"{suite}_wbtest.mbt").write_text(
                cases.replace("@moonscpi.", "@scpi."), encoding="utf-8"
            )
        # Compile the exact public example so imports and field accesses cannot drift.
        readme = (ROOT / "README.md").read_text(encoding="utf-8")
        examples = re.findall(r"^```moonbit\n(.*?)^```$", readme, re.M | re.S)
        if len(examples) != 1:
            raise ValueError("expected one executable MoonBit README example")
        (consumer / "meter_wbtest.mbt").write_text(examples[0], encoding="utf-8")
        subprocess.run([compiler, "update"], cwd=consumer, env=env, check=True, timeout=600)
        subprocess.run([compiler, "test", "--target", "all", "--deny-warn", "-p", "smoke/consumer"],
                       cwd=consumer, env=env, check=True, timeout=180)
        executable_dir = scratch / "bin"
        subprocess.run([compiler, "install", install_from, "--bin", str(executable_dir)],
                       cwd=consumer, env=env, check=True, timeout=180)
        executable = next(path for path in (executable_dir / "moonscpi.exe", executable_dir / "moonscpi")
                          if path.is_file())
        subprocess.run([sys.executable, str(integration),
                        "--binary", str(executable), "--artifacts", str(artifacts)],
                       cwd=consumer, env=env, check=True, timeout=480)
        if args.evidence:
            summary = json.loads((artifacts / "reviewer-demo" / "summary.json").read_bytes())
            assert summary["format"] == "moonscpi-review-demo-v2"
            assert (artifacts / "reviewer-demo" / "index.html").is_file()
            delivery["review_format"] = summary["format"]
            buffered = json.loads((artifacts / "buffered-readings" / "session" / "report.json").read_bytes())
            configured = json.loads((artifacts / "configuration-work-order" / "summary.json").read_bytes())
            multi_bench = json.loads((artifacts / "multi-bench" / "summary.json").read_bytes())
            quality = json.loads((artifacts / "quality" / "summary.json").read_bytes())
            matrix_summary = json.loads((artifacts / "matrix-work-order" / "summary.json").read_bytes())
            moonc = Path(compiler).with_name("moonc" + Path(compiler).suffix)
            mixed = json.loads((artifacts / "transport" / "summary.json").read_bytes())
            ready = json.loads((artifacts / "readiness" / "summary.json").read_bytes())
            series = json.loads((artifacts / "series" / "summary.json").read_bytes())
            handover = json.loads((artifacts / "handover" / "summary.json").read_bytes())
            delivery.update(
                chain_cases=json.loads((artifacts / "lot-chain" / "summary.json").read_bytes())["cases"],
                diagnosis_cases=json.loads((artifacts / "diagnosis" / "summary.json").read_bytes())["cases"],
                confirmation_cases=json.loads((artifacts / "confirmation" / "summary.json").read_bytes())["cases"],
                trail_cases=json.loads((artifacts / "confirmation" / "trail-summary.json").read_bytes())["cases"],
                recovery_lot=json.loads((artifacts / "lot-recovery" / "summary.json").read_bytes())["cases"],
                lot_cases=json.loads((artifacts / "lot" / "summary.json").read_bytes())["cases"],
                followup_cases=json.loads((artifacts / "followup" / "summary.json").read_bytes())["cases"],
                interval_cases=json.loads((artifacts / "interval" / "summary.json").read_bytes())["cases"],
                screen_cases=json.loads((artifacts / "screen" / "summary.json").read_bytes())["cases"],
                handover_cases=handover["cases"],
                series_cases=series["cases"],
                readiness_cases=ready["cases"],
                mixed_rounds=mixed["normal"], mixed_cycles=sum(item["cycles"] for item in mixed["cycles"]),
                mixed_faults=len(mixed["faults"]), mixed_serial=mixed["serial"],
                mixed_transports=mixed["transports"], mixed_exchanges=mixed["exchanges"],
                tool_version=version,
                compiler=subprocess.check_output([moonc, "-v"], env=env, text=True, timeout=15).strip(),
                consumer_targets=["wasm", "wasm-gc", "js", "native"],
                simulated_cases_passed=summary["passed"],
                buffered_readings=len(buffered["readings"]),
                configuration_cases_passed=configured["passed"],
                multi_bench_cases_passed=multi_bench["passed"],
                quality_rounds=quality["normal"],
                quality_faults=len(quality["faults"]),
                endurance_cycles=quality["endurance"]["cycles"],
                quality_batches=quality["batches"],
                matrix_rounds_passed=matrix_summary["nominal_rounds_passed"],
                matrix_cases_verified=matrix_summary["cases"],
            )
            args.evidence.parent.mkdir(parents=True, exist_ok=True)
            args.evidence.write_text(json.dumps(delivery, indent=2) + "\n", encoding="utf-8")
        print(f"PASS cold-cache install from {install_from} and independent MoonBit consumer", flush=True)


def inspect_archive(compiler, version, source, *, bind_commit=False):
    git = ["git", "-C", str(ROOT)]
    if bind_commit:
        assert not subprocess.check_output([*git, "status", "--porcelain"]), "clean source checkout required"
        commit = subprocess.check_output([*git, "rev-parse", "HEAD"], text=True).strip()
    subprocess.run([compiler, "package", "--list"], cwd=ROOT, check=True, timeout=180)
    archive = ROOT / "_build" / "publish" / f"bzhangui-moonscpi-{version}.zip"
    required = {
        "moon.mod", "moon.pkg", "LICENSE", "README.md", "framing.mbt",
        "plan.mbt", "profiles.mbt", "trace.mbt", "measure.mbt", "decimal.mbt", "waveform_limits_test.mbt", "batch.mbt", "compare.mbt",
        "recovery_history.mbt", "recovery_history_test.mbt", "cmd/moonscpi/lot_chain.mbt",
        "scripts/review_checks.py", "scripts/review_cases.zip", "scripts/chain_checks.py", "docs/lot-chain.md",
        "margin.mbt", "margin_test.mbt", "cmd/moonscpi/diagnosis.mbt",
        "scripts/diagnosis_checks.py", "docs/diagnosis.md",
        "confirmation.mbt", "confirmation_test.mbt", "cmd/moonscpi/confirmation.mbt",
        "scripts/confirmation_checks.py", "docs/confirmation.md",
        "confirmation_history.mbt", "confirmation_history_test.mbt", "cmd/moonscpi/confirmation_trail.mbt",
        "scripts/trail_checks.py", "docs/confirmation-trail.md",
        "recovery.mbt", "recovery_test.mbt", "cmd/moonscpi/lot_recovery.mbt",
        "examples/recovery-lot.json", "docs/lot-recovery.md", "scripts/recovery_checks.py",
        "lot.mbt", "lot_test.mbt", "cmd/moonscpi/lot.mbt", "cmd/moonscpi/lot_capture.mbt",
        "examples/lot.json", "docs/lot.md", "scripts/lot_checks.py",
        "followup.mbt", "followup_test.mbt", "cmd/moonscpi/followup.mbt",
        "examples/followup.json", "docs/followup.md", "scripts/followup_checks.py",
        "interval.mbt", "interval_test.mbt", "cmd/moonscpi/interval.mbt",
        "examples/interval.json", "docs/interval.md", "scripts/interval_checks.py",
        "screen.mbt", "screen_test.mbt", "cmd/moonscpi/screen.mbt",
        "scripts/screen_checks.py", "examples/screen.json", "docs/screen.md",
        "handover.mbt", "handover_test.mbt", "cmd/moonscpi/series_recovery.mbt",
        "scripts/handover_checks.py", "docs/handover.md",
        "series.mbt", "series_test.mbt", "cmd/moonscpi/series.mbt",
        "scripts/series_checks.py", "examples/series.json", "docs/series.md",
        "readiness.mbt", "readiness_test.mbt", "cmd/moonscpi/readiness.mbt",
        "scripts/readiness_checks.py", "examples/readiness.json", "docs/readiness.md",
        "native/moon.pkg", "native/wire.mbt", "native/serial.c", "endpoint.mbt",
        "scripts/visa_bridge.py", "scripts/transport_checks.py", "docs/transports.md",
        "examples/serial.json", "examples/meter-2000.json", "examples/mock-meter.json",
        "native/capture.mbt", "cmd/moonscpi/moon.pkg", "cmd/moonscpi/main.mbt",
        "cmd/moonscpi/archive.mbt", "examples/scope.json", "examples/dmm.json",
        "examples/power.json", "examples/keysight-e36300.json", "examples/trace-v1-power.json",
        "cmd/moonscpi/batch_run.mbt", "cmd/moonscpi/batch_report.mbt",
        "cmd/moonscpi/batch_archive.mbt", "cmd/moonscpi/batch_diff.mbt",
        "cmd/moonscpi/evidence_bundle.mbt", "cmd/moonscpi/evidence_manifest.mbt",
        "cmd/moonscpi/evidence_zip.mbt", "docs/evidence-bundle.md",
        "cmd/moonscpi/evidence_gate.mbt", "docs/ci-gate.md",
        "cmd/moonscpi/baseline_catalog.mbt", "examples/baseline-catalog.json",
        "examples/gate-baseline-pro.json", "examples/tolerances-pro.json", "docs/baseline-catalog.md",
        "cmd/moonscpi/bench_job.mbt", "cmd/moonscpi/bench_run.mbt", "cmd/moonscpi/bench_report.mbt",
        "docs/bench-job.md", "examples/work-order.json", "scripts/cli_bundle.py",
        "docs/third-party.md", "licenses/simdutf-MIT.txt",
        "cmd/moonscpi/job_recovery.mbt", "cmd/moonscpi/job_proof.mbt",
        "cmd/moonscpi/job_compare.mbt", "docs/recoverable-jobs.md",
        "cmd/moonscpi/lab_pack.mbt", "cmd/moonscpi/baseline_review.mbt",
        "cmd/moonscpi/simulator.mbt", "cmd/moonscpi/job_trend.mbt",
        "scripts/team_checks.py", "scripts/compatibility.py", "docs/team-workflow.md",
        "examples/simulator-power.json",
        "examples/gate-baseline.json", "examples/approved-baseline.sha256",
        "examples/tolerances.json", "docs/replay-and-compare.md",
        "examples/batch-three-boards.json", "docs/batch.md", "docs/e36300.md", "scripts/integration.py",
        "cmd/moonscpi/review_demo.mbt", "cmd/moonscpi/review_page.mbt", "docs/reviewer-demo.md", "docs/demo-report.png", "scripts/package_smoke.py",
        "examples/dmm-buffered.json", "examples/simulator-dmm.json", "docs/buffered-readings.md",
        "configuration.mbt", "cmd/moonscpi/config_demo.mbt", "docs/configuration-work-order.md",
        "bench.mbt", "native/bench_capture.mbt", "cmd/moonscpi/bench_evidence.mbt",
        "cmd/moonscpi/bench_demo.mbt", "docs/multi-instrument-bench.md",
        "matrix.mbt", "cmd/moonscpi/matrix_work_order.mbt", "docs/matrix-work-order.md",
        "quality.mbt", "examples/quality-lot.json", "scripts/quality_checks.py", "docs/quality.md",
        "cmd/moonscpi/quality_trend.mbt", "cmd/moonscpi/scheduler.mbt", "cmd/moonscpi/endurance.mbt",
        "examples/matrix-5v.json", "scripts/matrix_checks.py",
    }
    with zipfile.ZipFile(archive) as package:
        names = package.namelist()
        assert len(names) == len(set(names)), "duplicate package entries"
        assert required.issubset(names), required.difference(names)
        assert package.testzip() is None
        for name in names:
            path = PurePosixPath(name)
            assert not path.is_absolute() and ".." not in path.parts
            assert "\\" not in name and ":" not in name
            assert not any(part.startswith(".") or part in {"_build", "申报资料"} for part in path.parts)
            assert "review-output" not in path.parts, name
            assert not name.endswith(".trace.json"), name
            if bind_commit:
                committed = subprocess.check_output([*git, "show", f"{commit}:{name}"])
                assert package.read(name) == committed, f"package content differs from {commit}:{name}"
        package.extractall(source)
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    print(f"PASS archive: {len(names)} entries, SHA-256 {digest}", flush=True)
    delivery = {"origin": "source-archive", "archive_entries": len(names), "archive_sha256": digest}
    if bind_commit:
        delivery["commit"] = commit
    return delivery


if __name__ == "__main__":
    main()
