///|
fn plan_for_test() -> @moonscpi.Plan raise {
  let text =
    #|{"name":"meter","expected_idn_prefix":"ACME,","steps":[{"kind":"scalar","name":"voltage","query":"READ?","samples":2,"unit":"V","min":4.9,"max":5.1}]}
  @moonscpi.Plan::parse(text)
}

///|
test "reject unknown keys, repeated keys, injected commands and invalid limits" {
  for
    plan in [
      "{\"name\":\"n\",\"name\":\"other\",\"steps\":[]}", "{\"name\":\"n\",\"foo\":true,\"steps\":[{\"kind\":\"scalar\",\"name\":\"x\",\"query\":\"READ?\"}]}",
      "{\"name\":\"n\",\"steps\":[{\"kind\":\"scalar\",\"name\":\"x\",\"query\":\"RST;READ?\"}]}",
      "{\"name\":\"n\",\"steps\":[{\"kind\":\"scalar\",\"name\":\"x\",\"query\":\"READ?\",\"min\":8,\"max\":3}]}",
      "{\"name\":\"n\",\"steps\":[{\"kind\":\"scalar\",\"name\":\"x\",\"query\":\"READ?\",\"samples\":0.5}]}",
      "{\"name\":\"n\",\"steps\":[{\"kind\":\"scalar\",\"name\":\"x\",\"query\":\"READ?\"},{\"kind\":\"scalar\",\"name\":\"x\",\"query\":\"READ?\"}]}",
    ] {
    let result = Ok(@moonscpi.Plan::parse(plan[:])) catch { e => Err(e) }
    assert_true(result is Err(@moonscpi.PlanError(_)))
  }
}

///|
test "scientific scalar, limits, trace roundtrip and CSV" {
  let plan = plan_for_test()
  let requests = plan.requests()
  let trace : @moonscpi.Trace = {
    exchanges: [
      { request: requests[0], bytes: b"ACME,one\n", },
      { request: requests[1], bytes: b" +5.1E+0\t\r\n", },
      { request: requests[2], bytes: b"4.8\n", },
    ],
    failure: None,
  }
  let saved = trace.to_json().stringify()
  let replay = @moonscpi.Trace::parse(saved[:])
  assert_eq(replay.to_json().stringify(), saved)
  let report = plan.evaluate(replay)
  assert_eq(report.status(), 2)
  assert_true(report.to_csv().contains("4.8,\"V\",false"))
}

///|
test "query headers require a nonempty mnemonic at each level" {
  for query in ["?", ":?", "*:IDN?", "A::B?", "A:?", "3READ?"] {
    let plan = "{\"name\":\"n\",\"steps\":[{\"kind\":\"scalar\",\"name\":\"x\",\"query\":\"" +
      query +
      "\"}]}"
    let result = Ok(@moonscpi.Plan::parse(plan[:])) catch { e => Err(e) }
    assert_true(result is Err(@moonscpi.PlanError(_)))
  }
}

///|
test "corrupt replay and request mismatch are rejected" {
  let bad =
    #|{"format":"moonscpi-trace-v1","exchanges":[{"query":"*IDN?","mode":"text","wire_hex":"xx"}],"failure":"link"}
  let parsed = Ok(@moonscpi.Trace::parse(bad)) catch { e => Err(e) }
  assert_true(parsed is Err(@moonscpi.TraceError(_)))
  let plan = plan_for_test()
  let trace : @moonscpi.Trace = {
    exchanges: [
      { request: { query: "*IDN?", mode: Block(LF), }, bytes: b"ACME,one\n", },
    ],
    failure: Some("link"),
  }
  let result = Ok(plan.evaluate(trace)) catch { e => Err(e) }
  assert_true(result is Err(@moonscpi.TraceError(_)))
}

///|
test "report preserves completed sample when next value is malformed" {
  let plan = plan_for_test()
  let requests = plan.requests()
  for raw in [b"NaN\n", b"1e999\n", b"4.9;5.0\n", b"4.9junk\n"] {
    let trace : @moonscpi.Trace = {
      exchanges: [
        { request: requests[0], bytes: b"ACME,one\n", },
        { request: requests[1], bytes: b"5\n", },
        { request: requests[2], bytes: raw, },
      ],
      failure: None,
    }
    let report = plan.evaluate(trace)
    assert_eq(report.status(), 1)
    assert_eq(report.readings.length(), 1)
  }
}

///|
test "waveform and following scalar share the report point limit" {
  let config =
    #|{"name":"mixed","steps":[{"kind":"waveform","name":"wave","preamble":":WAV:PRE?","query":":WAV:DATA?","encoding":"u8"},{"kind":"scalar","name":"voltage","query":"READ?"}]}
  let plan = @moonscpi.Plan::parse(config)
  let requests = plan.requests()
  let trace : @moonscpi.Trace = {
    exchanges: [
      { request: requests[0], bytes: b"ACME,scope,1,1.0\n", },
      { request: requests[1], bytes: b"0,0,200000,1,1,0,0,1,0,0\n", },
      {
        request: requests[2],
        bytes: b"#6200000" + Bytes::make(200000, b'A') + b"\n",
      },
      { request: requests[3], bytes: b"5.02\n", },
    ],
    failure: None,
  }
  let report = plan.evaluate(trace)
  assert_eq(report.status(), 1)
  assert_eq(report.readings.length(), @moonscpi.MAX_REPORT_POINTS)
  assert_eq(report.failure, Some("total report point count exceeds limit"))
  trace.exchanges[1] = {
    request: requests[1],
    bytes: b"0,0,199999,1,1,0,0,1,0,0\n",
  }
  trace.exchanges[2] = {
    request: requests[2],
    bytes: b"#6199999" + Bytes::make(199999, b'A') + b"\n",
  }
  let exact = plan.evaluate(trace)
  assert_eq(exact.status(), 0)
  assert_eq(exact.readings.length(), @moonscpi.MAX_REPORT_POINTS)
  assert_eq(exact.readings.last().unwrap().value, 5.02)
  let buffered_config = config.replace_all(
    old="\"kind\":\"scalar\",\"name\":\"voltage\"",
    new="\"kind\":\"scalar-list\",\"samples\":2,\"name\":\"voltage\"",
  )
  let buffered = @moonscpi.Plan::parse(buffered_config[:])
  trace.exchanges[3] = { request: requests[3], bytes: b"5.02,4.98\n", }
  let rejected = buffered.evaluate(trace)
  assert_eq(rejected.status(), 1)
  assert_eq(rejected.readings.length(), @moonscpi.MAX_REPORT_POINTS - 1)
  assert_eq(rejected.failure, Some("total report point count exceeds limit"))
}

///|
test "buffered acquisition decodes a complete list and preserves other steps on replay" {
  let config =
    #|{"name":"mixed","expected_idn":"ACME,meter,1,2.0","steps":[{"kind":"scalar","name":"start","query":"READ?"},{"kind":"scalar-list","name":"burst","query":"FETC?","samples":3,"unit":"V","min":4.95,"max":5.05},{"kind":"scalar","name":"end","query":"READ?"}]}
  let plan = @moonscpi.Plan::parse(config)
  let requests = plan.requests()
  assert_eq(requests.map(r => r.query), ["*IDN?", "READ?", "FETC?", "READ?"])
  let trace : @moonscpi.Trace = {
    exchanges: [
      { request: requests[0], bytes: b"ACME,meter,1,2.0\r\n", },
      { request: requests[1], bytes: b"3.3\n", },
      { request: requests[2], bytes: b" +5.001e0,4.999, +5.05\r\n", },
      { request: requests[3], bytes: b"3.4\n", },
    ],
    failure: None,
  }
  let saved = trace.to_json().stringify()
  let replay = plan.evaluate(@moonscpi.Trace::parse(saved[:]))
  assert_eq(replay.status(), 0)
  assert_eq(replay.readings.map(r => r.value), [3.3, 5.001, 4.999, 5.05, 3.4])
  assert_eq(replay.readings.map(r => r.index), [0, 0, 1, 2, 0])
  assert_eq(replay.readings[1].unit, "V")
  assert_eq(replay.readings[1].seconds, None)
  for
    invalid in [
      b"5,5\n", b"5,5,5,5\n", b"5,5,5,\n", b"5,,5\n", b"5,NaN,5\n", b"5,1e999,5\n",
      b"5,5,5",
    ] {
    trace.exchanges[2] = { request: requests[2], bytes: invalid, }
    let report = plan.evaluate(trace)
    assert_eq(report.status(), 1)
    assert_eq(report.readings.map(r => r.value), [3.3])
  }
  trace.exchanges[0] = { request: requests[0], bytes: b"ACME,meter,11,2.0\n", }
  let rejected = plan.evaluate(trace)
  assert_eq(rejected.status(), 1)
  assert_eq(rejected.readings.length(), 0)
  assert_true(rejected.failure.unwrap().contains("exact plan identity"))
}

///|
test "buffered steps require an explicit integer sample count and a non-profile plan" {
  for
    config in [
      (
        #|{"name":"n","steps":[{"kind":"scalar-list","name":"x","query":"FETC?"}]}
      ),
      (
        #|{"name":"n","steps":[{"kind":"scalar-list","name":"x","query":"FETC?","samples":101}]}
      ),
      (
        #|{"name":"n","steps":[{"kind":"scalar-list","name":"x","query":"FETC?","samples":2.5}]}
      ),
      (
        #|{"name":"n","profile":"keysight-e36300","steps":[{"kind":"scalar-list","name":"x","query":"FETC?","samples":3}]}
      ),
      (
        #|{"name":"n","expected_idn_prefix":"ACME,","expected_idn":"ACME,meter","steps":[{"kind":"scalar-list","name":"x","query":"FETC?","samples":3}]}
      ),
    ] {
    let parsed = Ok(@moonscpi.Plan::parse(config[:])) catch { e => Err(e) }
    assert_true(parsed is Err(@moonscpi.PlanError(_)))
  }
}

///|
test "SCPI responses cannot silently turn an out-of-range nonzero value into zero" {
  let text =
    #|{"name":"low current","steps":[{"kind":"scalar","name":"leak","query":"READ?","min":0,"max":0}]}
  let plan = @moonscpi.Plan::parse(text)
  let r = plan.requests()
  for
    (data, expected) in [
      (b"1e-450\n", 1),
      (b"-2e-9999\n", 1),
      (b"0.00E-999\n", 0),
      (b"-0\n", 0),
      (b"5e-324\n", 2),
    ] {
    let report = plan.evaluate({
      exchanges: [
        { request: r[0], bytes: b"ACME,Meter\n", },
        { request: r[1], bytes: data, },
      ],
      failure: None,
    })
    assert_eq(report.status(), expected)
  }
}

///|
test "nonzero plan bounds and tolerances below Double range are rejected" {
  let text =
    #|{"name":"meter","steps":[{"kind":"scalar","name":"voltage","query":"READ?","min":1e-450}]}
  let result = Ok(@moonscpi.Plan::parse(text)) catch { e => Err(e) }
  assert_true(result is Err(@moonscpi.PlanError(_)))
  let tol = Ok(@moonscpi.Tolerances::parse("{\"V\":-1e-999}")) catch {
    e => Err(e)
  }
  assert_true(tol is Err(@moonscpi.PlanError(_)))
}
