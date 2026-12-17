///|
fn meter_for_audit() -> @moonscpi.Plan raise {
  let text =
    #|{"name":"meter","expected_idn":"A,B,C,D","configuration_checks":[{"name":"range","query":"RANG?","min":9,"max":11}],"steps":[{"name":"data","kind":"scalar","query":"READ?"}]}
  @moonscpi.Plan::parse(text)
}

///|
fn read_range(value : Bytes) -> @moonscpi.Readiness raise {
  let plan = meter_for_audit()
  let requests = plan.requests()
  plan.readiness({
    exchanges: [
      { request: requests[0], bytes: b"A,B,C,D\n", },
      { request: requests[1], bytes: value, },
    ],
    failure: None,
  })
}

///|
test "configuration-only schedule never reaches READ?" {
  let plan = meter_for_audit()
  assert_eq(plan.readiness_queries(), ["*IDN?", "RANG?"])
  let r = read_range(b"10.00\n")
  assert_true(r.failure is None)
  r.check_setting(0, read_range(b"+1E1\r\n").settings[0])
  let changed = read_range(b"11\n")
  assert_true(changed.failure is None)
  let result = Ok(r.check_setting(0, changed.settings[0])) catch { e => Err(e) }
  assert_true(result is Err(@moonscpi.MeasurementError(_)))
}

///|
test "invalid readbacks and transport failure cannot be approved" {
  for bytes in [b"NaN\n", b"12\n", b"10V\n", b"\n"] {
    assert_true(read_range(bytes).failure is Some(_))
  }
  let plan = meter_for_audit()
  let stopped = plan.readiness({
    exchanges: [],
    failure: Some("connect timeout"),
  })
  assert_true(stopped.failure is Some("connect timeout"))
  let wrong = plan.readiness({
    exchanges: [{ request: plan.requests()[0], bytes: b"A,B,E,D\n", }],
    failure: Some("wrong device"),
  })
  assert_true(wrong.failure is Some(_))
  assert_eq(wrong.identity, Some("A,B,E,D"))
}

///|
test "reject missing, extra and reordered readiness exchanges" {
  let plan = meter_for_audit()
  let q = plan.requests()
  let id : @moonscpi.Exchange = { request: q[0], bytes: b"A,B,C,D\n", }
  let setting : @moonscpi.Exchange = { request: q[1], bytes: b"10\n", }
  let extra : @moonscpi.Exchange = { request: q[2], bytes: b"5\n", }
  for exchanges in [[id], [setting, id], [id, setting, extra], [id, extra]] {
    let result = Ok(plan.readiness({ exchanges, failure: None, })) catch {
      e => Err(e)
    }
    assert_true(result is Err(@moonscpi.TraceError(_)))
  }
}
