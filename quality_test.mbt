///|
test "history preserves recovery and alternating faults" {
  let quality = @moonscpi.analyze_attempts([2, 2, 0, 2, 0])
  assert_true(quality.recovered && quality.intermittent)
  assert_eq(quality.longest_failure, 2)
  assert_eq(quality.transitions, 3)
}

///|
test "blocked captures are not measurement regressions" {
  let quality = @moonscpi.analyze_attempts([1, 0, 1, 0])
  assert_false(quality.intermittent || quality.recovered)
  assert_eq(quality.longest_failure, 0)
}

///|
test "settling waits for the entire trailing window" {
  let text =
    #|{"format":"moonscpi-bench-plan-v1","name":"load","roles":{"p":{"name":"source","expected_idn":"a","steps":[{"kind":"scalar","name":"v","unit":"V","query":"V?"}]},"m":{"name":"meter","expected_idn":"b","steps":[{"kind":"scalar","name":"v","unit":"V","query":"V?"}]}},"max_window_ms":1000,"stability":{"role":"p","query":"S?","min":4.98,"max":5.02,"count":3,"spread":0.01,"interval_ms":1,"deadline_ms":100},"metrics":[{"name":"drop","kind":"voltage-drop","supply":{"role":"p","step":"v"},"load":{"role":"m","step":"v"},"max_mv":50,"tolerance_mv":10}]}
  let rule = @moonscpi.BenchPlan::parse(text).stability.unwrap()
  assert_false(rule.ready([5.0, 5.0]))
  assert_false(rule.ready([4.98, 5.0, 5.02]))
  assert_false(rule.ready([5.1, 5.1, 5.1]))
  assert_true(rule.ready([5.2, 5.0, 5.001, 5.002]))
}
