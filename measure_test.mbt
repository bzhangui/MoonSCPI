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
}
