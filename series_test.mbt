///|
test "sample deviation and signed drift use all readings" {
  let s = @moonscpi.series_statistics([24.0, 23.0, 22.0, 21.0, 20.0][:])
  assert_eq(s.mean_mv, 22.0)
  assert_eq(s.drift_mv, -4.0)
  assert_eq(s.span_mv, 4.0)
  assert_true((s.stddev_mv - 1.58113883008419).abs() < 1.0e-12)
  assert_eq(s.min_round, 5)
  assert_eq(s.max_round, 1)
}

///|
test "equal extrema locate first occurrence" {
  let s = @moonscpi.series_statistics([1.0, 1.0, 1.0][:])
  assert_eq(s.stddev_mv, 0.0)
  assert_eq(s.min_round, 1)
  assert_eq(s.max_round, 1)
}

///|
test "refuse incomplete or nonfinite statistics" {
  for
    xs in [
      [1.0],
      [],
      [1.0, 0.0 / 0.0],
      [1.0e308, -1.0e308],
      Array::make(129, 0.0),
    ] {
    let result = Ok(@moonscpi.series_statistics(xs[:])) catch { e => Err(e) }
    assert_true(result is Err(_))
  }
}

///|
test "series limits compare exact thresholds and require complete metrics" {
  let plan =
    #|{"format":"moonscpi-bench-plan-v1","name":"5 V","max_window_ms":300,"roles":{"source":{"name":"power","expected_idn":"A","steps":[{"kind":"scalar","name":"v","unit":"V","query":"MEAS:VOLT?"}]},"meter":{"name":"DMM","expected_idn":"B","steps":[{"kind":"scalar","name":"v","unit":"V","query":"READ?"}]}},"metrics":[{"name":"drop","kind":"voltage-drop","supply":{"role":"source","step":"v"},"load":{"role":"meter","step":"v"},"max_mv":50,"tolerance_mv":3}]}
  let rules =
    #|{"format":"moonscpi-series-v1","board":"B","rounds":3,"interval_ms":0,"limits":{"drop":{"max_span_mv":2,"max_abs_drift_mv":2,"max_stddev_mv":1}}}
  let policy = @moonscpi.BenchPlan::parse(plan).series_policy(rules)
  let exported = policy.rules_for("Board-A")
  let copy = @moonscpi.BenchPlan::parse(plan).series_policy(
    exported.stringify()[:],
  )
  assert_true(copy.same_conditions(policy))
  assert_eq(copy.board, "Board-A")
  assert_true(policy.judge(Map([("drop", [1.0, 2.0, 3.0])])).0)
  assert_false(policy.judge(Map([("drop", [1.0, 3.0, 1.0])])).0)
  let result = Ok(policy.judge(Map([("drop", [1.0, 2.0])]))) catch {
    e => Err(e)
  }
  assert_true(result is Err(_))
}
