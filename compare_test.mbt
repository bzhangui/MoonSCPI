///|
fn voltage_plan(voltage_query : String) -> @moonscpi.Plan raise {
  let text = "{\"name\":\"comparison\",\"steps\":[{\"kind\":\"scalar\",\"name\":\"voltage\",\"query\":\"" +
    voltage_query +
    "\"}]}"
  @moonscpi.Plan::parse(text[:])
}

///|
fn point(
  index : Int32,
  value : Double,
  unit~ : String = "V",
  time~ : Double? = None,
  passed~ : Bool = true,
) -> @moonscpi.Reading {
  { step: "voltage", index, seconds: time, value, unit, passed, }
}

///|
test "reading comparison applies inclusive absolute tolerance and tracks verdict independently" {
  let plan = voltage_plan("READ?")
  let tolerance = @moonscpi.Tolerances::parse("{\"V\":0.125}")
  let before = [point(0, 1.0), point(1, 1.0), point(2, 2.0), point(3, 1.0)]
  let after = [
    point(0, 1.0),
    point(1, 1.125),
    point(2, 2.0, passed=false),
    point(3, 1.25),
  ]
  let report = plan.compare_readings(plan, before[:], after[:], tolerance)
  assert_eq(report.stable, 1)
  assert_eq(report.within_tolerance, 1)
  assert_eq(report.beyond_tolerance, 1)
  assert_eq(report.verdict_changes, 1)
  assert_eq(report.incomparable, 0)
}

///|
test "comparing different units, times, queries, or missing readings yields no numeric delta" {
  let plan = voltage_plan("READ?")
  let before = [point(0, 1.0), point(1, 1.0, time=Some(2.0)), point(2, 2.0)]
  let after = [
    point(0, 1.0, unit="mV"),
    point(1, 1.0, time=Some(3.0)),
    point(3, 2.0),
  ]
  let exact = @moonscpi.Tolerances::exact()
  let report = plan.compare_readings(plan, before[:], after[:], exact)
  assert_eq(report.incomparable, 4)
  let details = report.to_json().stringify()
  for
    reason in [
      "unit_changed", "time_changed", "missing_current", "missing_baseline",
    ] {
    assert_true(details.contains(reason))
  }
  assert_true(!details.contains("\"delta\""))
  let other = voltage_plan("FETC?")
  let diff = plan.compare_readings(other, before[:1], before[:1], exact)
  assert_true(diff.to_json().stringify().contains("query_changed"))
}

///|
test "invalid tolerances and overflowing differences are rejected or flagged" {
  for
    text in [
      "{\"V\":-0.1}", "{\"V\":1e999}", "{\"V\":\"0.1\"}", "{\"V\":0,\"V\":1}", "[]",
    ] {
    let result = Ok(@moonscpi.Tolerances::parse(text[:])) catch { e => Err(e) }
    assert_true(result is Err(@moonscpi.PlanError(_)))
  }
  let plan = voltage_plan("READ?")
  let before = [point(0, -1.7e308)]
  let after = [point(0, 1.7e308)]
  let diff = plan.compare_readings(
    plan,
    before[:],
    after[:],
    @moonscpi.Tolerances::exact(),
  )
  assert_eq(diff.incomparable, 1)
  assert_true(diff.to_json().stringify().contains("non_finite_delta"))
}

///|
test "comparing buffered and repeated readings or different buffer sizes requires matching acquisition" {
  let config =
    #|{"name":"comparison","steps":[{"kind":"scalar-list","name":"voltage","query":"READ?","samples":2,"unit":"V"}]}
  let buffered = @moonscpi.Plan::parse(config)
  let different_count = @moonscpi.Plan::parse(
    config.replace_all(old="\"samples\":2", new="\"samples\":3")[:],
  )
  let repeated = voltage_plan("READ?")
  let rows = [point(0, 4.99)]
  let tolerances = @moonscpi.Tolerances::exact()
  assert_eq(
    buffered.compare_readings(buffered, rows[:], rows[:], tolerances).stable,
    1,
  )
  for other in [different_count, repeated] {
    let diff = buffered.compare_readings(other, rows[:], rows[:], tolerances)
    assert_eq(diff.incomparable, 1)
    assert_true(diff.to_json().stringify().contains("acquisition_changed"))
  }
}

///|
test "comparison respects inclusive decimal tolerances without hiding a real change" {
  let plan = voltage_plan("READ?")
  let tol = @moonscpi.Tolerances::parse("{\"V\":0.001}")
  for (a, b) in [(5.0, 5.001), (5.001, 5.0), (-5.0, -5.001)] {
    let diff = plan.compare_readings(
      plan,
      [point(0, a)][:],
      [point(0, b)][:],
      tol,
    )
    assert_eq(diff.within_tolerance, 1)
  }
  for (a, b) in [(5.0, 5.001000000000001), (0.0, 0.0010000000000000002)] {
    let diff = plan.compare_readings(
      plan,
      [point(0, a)][:],
      [point(0, b)][:],
      tol,
    )
    assert_eq(diff.beyond_tolerance, 1)
  }
  let exact = @moonscpi.Tolerances::exact()
  assert_eq(
    plan.compare_readings(
      plan,
      [point(0, 5.0)][:],
      [point(0, 5.000000000000001)][:],
      exact,
    ).beyond_tolerance,
    1,
  )
}

///|
test "waveforms with different wire encodings or scaling conventions are incomparable" {
  let text =
    #|{"name":"scope","steps":[{"kind":"waveform","name":"voltage","query":":WAV:DATA?","preamble":":WAV:PRE?","unit":"V","encoding":"u8"}]}
  let plan = @moonscpi.Plan::parse(text)
  let samples = [point(0, 0.02, time=Some(0.0))]
  let tol = @moonscpi.Tolerances::exact()
  assert_eq(plan.compare_readings(plan, samples[:], samples[:], tol).stable, 1)
  for
    other in [
      text.replace_all(old="u8", new="i8"),
      text.replace_all(old="u8", new="i16be"),
      text.replace_all(
        old="\"steps\"",
        new="\"profile\":\"rigol-ds1000z\",\"steps\"",
      ),
    ] {
    let diff = plan.compare_readings(
      @moonscpi.Plan::parse(other[:]),
      samples[:],
      samples[:],
      tol,
    )
    assert_eq(diff.incomparable, 1)
    assert_true(diff.to_json().stringify().contains("acquisition_changed"))
  }
}

///|
test "decimal comparison also handles scientific notation and opposite signs" {
  let plan = voltage_plan("READ?")
  for
    (t, a, b) in [
      ("1e-10", 1.0e-8, 1.01e-8),
      ("1e24", 4.0e24, 5.0e24),
      ("0.3", -0.1, 0.2),
    ] {
    let limit = "{\"V\":" + t + "}"
    let diff = plan.compare_readings(
      plan,
      [point(0, a)][:],
      [point(0, b)][:],
      @moonscpi.Tolerances::parse(limit[:]),
    )
    assert_eq(diff.within_tolerance, 1)
  }
}
