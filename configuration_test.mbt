///|
fn configuration_plan() -> @moonscpi.Plan raise {
  let plan =
    #|{"name":"settings","expected_idn":"Lab,DMM,A,1.0","session_timeout_ms":2000,"configuration_checks":[{"name":"mode","query":"CONF?","equals":"VOLT:DC"},{"name":"range","query":"RANG?","min":9,"max":11,"timeout_ms":200}],"steps":[{"kind":"scalar","name":"voltage","query":"READ?","unit":"V","timeout_ms":600}]}
  @moonscpi.Plan::parse(plan)
}

///|
fn configuration_trace(
  plan : @moonscpi.Plan,
  range : Bytes,
  voltage : Bytes,
) -> @moonscpi.Trace {
  let requests = plan.requests()
  let exchanges : Array[@moonscpi.Exchange] = [
    { request: requests[0], bytes: b"Lab,DMM,A,1.0\r\n", },
    { request: requests[1], bytes: b" VOLT:DC \r\n", },
    { request: requests[2], bytes: range, },
    { request: requests[3], bytes: voltage, },
  ]
  { exchanges, failure: None, }
}

///|
test "configuration and query deadlines are part of the portable request schedule" {
  let plan = configuration_plan()
  assert_eq(plan.requests().map(request => request.query), [
    "*IDN?", "CONF?", "RANG?", "READ?",
  ])
  assert_eq(plan.scheduled_requests().map(entry => entry.1), [
    None,
    None,
    Some(200),
    Some(600),
  ])
  assert_eq(plan.session_timeout_ms(), Some(2000))
  let preview = plan.describe_requests().stringify()
  assert_true(preview.contains("\"configuration_checks\":"))
  assert_true(preview.contains("\"session_timeout_ms\":2000"))
}

///|
test "configuration checks stop replay before readings and retain the observed bad setting" {
  let plan = configuration_plan()
  let normal = plan.evaluate(configuration_trace(plan, b"10\n", b"5.0\n"))
  assert_eq(normal.readings.length(), 1)
  for bad in [b"100\n", b"NAN\n", b"1e999\n"] {
    let trace = configuration_trace(plan, bad, b"5.0\n")
    let archived = trace.to_json().stringify()
    let report = plan.evaluate(@moonscpi.Trace::parse(archived[:]))
    assert_eq(report.status(), 1)
    assert_eq(report.readings.length(), 0)
    assert_eq(
      normal.configuration_issue(report),
      Some(("configuration_mismatch", ["range"])),
    )
    assert_true(report.failure.unwrap().contains("configuration range"))
  }
  let partial = configuration_trace(plan, b"10\n", b"5.0\n")
  let lost : @moonscpi.Trace = {
    exchanges: partial.exchanges[:2].to_owned(),
    failure: Some("query 3: closed"),
  }
  let report = plan.evaluate(lost)
  assert_eq(report.readings.length(), 0)
  assert_eq(report.failure, Some("query 3: closed"))
  assert_eq(normal.configuration_issue(report), None)
}

///|
test "accepted settings compare numerically with the baseline before evaluating drift" {
  let plan = configuration_plan()
  let baseline = plan.evaluate(configuration_trace(plan, b"10\n", b"5.0\n"))
  let same = plan.evaluate(configuration_trace(plan, b"+1.0E1\r\n", b"5.2\n"))
  let changed = plan.evaluate(configuration_trace(plan, b"11\n", b"5.0\n"))
  assert_eq(baseline.configuration_issue(same), None)
  assert_eq(changed.status(), 0)
  assert_eq(
    baseline.configuration_issue(changed),
    Some(("configuration_changed", ["range"])),
  )
  let difference = plan.compare_readings(
    plan,
    baseline.readings[:],
    same.readings[:],
    @moonscpi.Tolerances::exact(),
  )
  assert_eq(difference.beyond_tolerance, 1)
}

///|
test "configuration accepts only an explicit readback rule and bounded deadlines" {
  let step = "\"steps\":[{\"kind\":\"scalar\",\"name\":\"v\",\"query\":\"READ?\"}]"
  for
    invalid in [
      "\"configuration_checks\":{}", "\"configuration_checks\":[{\"name\":\"a\",\"query\":\"CONF?\",\"equals\":\"VOLT\",\"min\":0}]",
      "\"configuration_checks\":[{\"name\":\"a\",\"query\":\"RANG?\",\"min\":10,\"max\":9}]",
      "\"configuration_checks\":[{\"name\":\"a\",\"query\":\"READ?\",\"min\":0,\"max\":9}]",
      "\"configuration_checks\":[{\"name\":\"a\",\"query\":\"CONF?\",\"equals\":\"VOLT\",\"timeout_ms\":0}]",
      "\"session_timeout_ms\":1.5", "\"session_timeout_ms\":3600001",
    ] {
    let text = "{\"name\":\"plan\"," + step + "," + invalid + "}"
    let result = Ok(@moonscpi.Plan::parse(text[:])) catch {
      error => Err(error)
    }
    assert_true(result is Err(@moonscpi.PlanError(_)))
  }
}
