///|
fn test_bench_plan() -> @moonscpi.BenchPlan raise {
  let source =
    #|{"format":"moonscpi-bench-plan-v1","name":"5 V","max_window_ms":100,"roles":{"source":{"name":"s","expected_idn":"LAB,PSU,1,1","steps":[{"kind":"scalar","name":"v","query":"READ?","unit":"V"}]},"meter":{"name":"d","expected_idn":"LAB,DMM,1,1","configuration_checks":[{"name":"range","query":"RANG?","min":9,"max":11}],"steps":[{"kind":"scalar-list","name":"v","query":"FETC?","samples":2,"unit":"mV"}]},"scope":{"name":"o","expected_idn":"LAB,SCOPE,1,1","steps":[{"kind":"waveform","name":"r","query":"WAV:DATA?","preamble":"WAV:PRE?","encoding":"u8","unit":"mV"}]}},"metrics":[{"name":"drop","kind":"voltage-drop","supply":{"role":"source","step":"v"},"load":{"role":"meter","step":"v"},"max_mv":50,"tolerance_mv":10},{"name":"ripple","kind":"peak-to-peak","source":{"role":"scope","step":"r"},"max_mv":50,"tolerance_mv":10}]}
  @moonscpi.BenchPlan::parse(source)
}

///|
fn bench_test_capture(
  role : @moonscpi.BenchRole,
  bytes : Array[Bytes],
  finish~ : Int64 = 50L,
) -> @moonscpi.BenchCapture {
  let exchanges : Array[@moonscpi.Exchange] = role.plan
    .requests()
    .mapi((index, request) => { request, bytes: bytes[index], })
  {
    role: role.name,
    trace: { exchanges, failure: None, },
    window: Some({ started_ms: 10L, finished_ms: finish, }),
  }
}

///|
fn test_bench_capture(
  plan : @moonscpi.BenchPlan,
  range~ : Bytes = b"10\n",
  meter~ : Bytes = b"4980,4980\n",
  finish~ : Int64 = 50L,
) -> Array[@moonscpi.BenchCapture] {
  [
    bench_test_capture(plan.roles[0], [b"LAB,PSU,1,1\n", b"5.0\n"]),
    bench_test_capture(plan.roles[1], [b"LAB,DMM,1,1\n", range, meter], finish~),
    bench_test_capture(plan.roles[2], [
      b"LAB,SCOPE,1,1\n", b"0,0,2,1,1,0,0,1,0,0\n", b"#12\x00\x1e\n",
    ]),
  ]
}

///|
test "portable bench measures voltage drop in mixed units and waveform peak-to-peak" {
  let plan = test_bench_plan()
  let captures = test_bench_capture(plan)
  let restored = captures.map(capture => {
    @moonscpi.BenchCapture::parse(capture.to_json().stringify()[:])
  })
  let report = plan.evaluate(restored)
  assert_eq(report.status, 0)
  assert_true(
    (report.measurements[0].value_mv.unwrap() - 20.0).abs() < 0.000001,
  )
  assert_true(
    (report.measurements[1].value_mv.unwrap() - 30.0).abs() < 0.000001,
  )
}

///|
test "bench gate separates configuration changes, regressions, and time-window failures" {
  let plan = test_bench_plan()
  let before = plan.evaluate(test_bench_capture(plan))
  let after = plan.evaluate(test_bench_capture(plan, range=b"11\n"))
  let (status, result) = plan.compare(before, after)
  assert_eq(status, 1)
  assert_true(result.stringify().contains("configuration_changed"))
  let regressed = plan.evaluate(test_bench_capture(plan, meter=b"4900,4900\n"))
  assert_eq(plan.compare(before, regressed).0, 2)
  let stale = plan.evaluate(test_bench_capture(plan, finish=120L))
  assert_eq(stale.measurements[0].reason, Some("capture_window_exceeded"))
  assert_eq(stale.measurements[1].status, 0)
  assert_eq(plan.compare(before, stale).0, 1)
}

///|
test "offline bench replay detects measurements before joint preflight passed" {
  let plan = test_bench_plan()
  let captures = test_bench_capture(plan)
  captures[2].trace.exchanges[0] = {
    request: plan.roles[2].plan.requests()[0],
    bytes: b"WRONG\n",
  }
  let result = Ok(plan.evaluate(captures)) catch { error => Err(error) }
  assert_true(result is Err(@moonscpi.TraceError(_)))
}

///|
test "bench binding checks role completeness and distinct endpoints" {
  let plan = test_bench_plan()
  let valid =
    #|{"format":"moonscpi-bench-layout-v1","roles":{"scope":{"host":"bench","port":5003},"source":{"host":"bench","port":5001},"meter":{"host":"bench","port":5002}}}
  assert_eq(plan.bind(valid).map(board => board.port), [5001, 5002, 5003])
  let conflict = valid.replace_all(old="5002", new="5001")
  let result = Ok(plan.bind(conflict[:])) catch { error => Err(error) }
  assert_true(result is Err(@moonscpi.PlanError(_)))
}
