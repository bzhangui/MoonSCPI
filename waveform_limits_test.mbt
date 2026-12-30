///|
fn scope_result(
  header : Bytes,
  block : Bytes,
  rigol~ : Bool = false,
) -> @moonscpi.Report raise {
  let profile = if rigol { "\"profile\":\"rigol-ds1000z\"," } else { "" }
  let spec =
    #|"name":"rail","steps":[{"kind":"waveform","name":"ch1","preamble":":WAV:PRE?","query":":WAV:DATA?","encoding":"u8","unit":"V","min":4.9,"max":5.1}]}
  let config = "{" + profile + spec
  let plan = @moonscpi.Plan::parse(config[:])
  let queries = plan.requests()
  plan.evaluate({
    exchanges: [
      { request: queries[0], bytes: b"RIGOL TECHNOLOGIES,DS1054Z,SIM,1\n", },
      { request: queries[1], bytes: header, },
      { request: queries[2], bytes: block, },
    ],
    failure: None,
  })
}

///|
test "waveform inclusive limits agree in the reading, JSON and CSV" {
  let report = scope_result(
    b"0,0,5,1,0.001,0,0,0.01,4.9,100\r\n", b"#15dinsx\n",
  )
  assert_eq(report.status(), 0)
  assert_eq(report.readings[4].value, 5.1)
  assert_true(report.to_csv().contains("5.1,\"V\",true"))
  assert_true(report.to_json() is { "status": Number(0.0, ..), .. })
}

///|
test "2560 scaled waveform decisions match integer units of 0.1 mV" {
  let block = b"#3256" + Bytes::makei(256, i => i.to_byte()) + b"\n"
  let mut good = 0
  for
    (header, gain, origin, reference) in [
      (b"0,0,256,1,1,0,0,0.01,4.9,100\n", 100, 49000, 100),
      (b"0,0,256,1,1,0,0,0.05,0,0\n", 500, 0, 0),
      (b"0,0,256,1,1,0,0,0.001,5,128\n", 10, 50000, 128),
      (b"0,0,256,1,1,0,0,0.005,4.5,0\n", 50, 45000, 0),
      (b"0,0,256,1,1,0,0,0.002,5,95\n", 20, 50000, 95),
      (b"0,0,256,1,1,0,0,0.025,4.8,100\n", 250, 48000, 100),
      (b"0,0,256,1,1,0,0,0.02,4.1,0\n", 200, 41000, 0),
      (b"0,0,256,1,1,0,0,0.1,0,0\n", 1000, 0, 0),
      (b"0,0,256,1,1,0,0,0.0125,4.1,50\n", 125, 41000, 50),
      (b"0,0,256,1,1,0,0,0.0001,5.09,30\n", 1, 50900, 30),
    ] {
    let report = scope_result(header, block)
    assert_eq(report.readings.length(), 256)
    for raw, reading in report.readings {
      let expected = (raw - reference) * gain + origin
      assert_eq(reading.passed, expected >= 49000 && expected <= 51000)
      if expected == 49000 || expected == 51000 {
        assert_eq(reading.value, expected.to_double() / 10000.0)
      }
      if reading.passed {
        good += 1
      }
    }
  }
  assert_eq(good, 540)
}

///|
test "waveform scale respects both origin conventions and genuine near misses" {
  let rigol = scope_result(b"0,0,1,1,1,0,0,+5E-2,3,5\n", b"#11n\n", rigol=true)
  assert_eq(rigol.status(), 0)
  assert_eq(rigol.readings[0].value, 5.1)
  let negative = scope_result(b"0,0,1,1,1,0,0,-2e-2,4.1,100\n", b"#11<\n")
  assert_eq(negative.status(), 0)
  assert_eq(negative.readings[0].value, 4.9)
  for
    header in [
      b"0,0,1,1,1,0,0,1,5.100000000000001,100\n", b"0,0,1,1,1,0,0,1,4.899999999999999,100\n",
    ] {
    assert_eq(scope_result(header, b"#11d\n").status(), 2)
  }
}

///|
test "signed 16-bit waveform with only a lower limit and a negative origin" {
  let text =
    #|{"name":"negative","steps":[{"kind":"waveform","name":"ch1","preamble":":WAV:PRE?","query":":WAV:DATA?","encoding":"i16le","min":-5.1}]}
  let p = @moonscpi.Plan::parse(text)
  let requests = p.requests()
  let report = p.evaluate({
    exchanges: [
      { request: requests[0], bytes: b"SCOPE\n", },
      { request: requests[1], bytes: b"1,0,3,1,1,0,0,1e-2,-4.9,0\n", },
      { request: requests[2], bytes: b"#16\xeb\xff\xec\xff\xed\xff\n", },
    ],
    failure: None,
  })
  assert_eq(report.status(), 2)
  assert_eq(report.readings.map(r => r.passed), [false, true, true])
  assert_eq(report.readings[1].value, -5.1)
}

///|
test "cancellation at a zero limit does not widen the accepted range" {
  let text =
    #|{"name":"zero","steps":[{"kind":"waveform","name":"ch1","preamble":":WAV:PRE?","query":":WAV:DATA?","encoding":"u8","max":0}]}
  let p = @moonscpi.Plan::parse(text)
  let requests = p.requests()
  let report = p.evaluate({
    exchanges: [
      { request: requests[0], bytes: b"SCOPE\n", },
      { request: requests[1], bytes: b"0,0,3,1,1,0,0,0.1,-0.3,0\n", },
      { request: requests[2], bytes: b"#13\x02\x03\x04\n", },
    ],
    failure: None,
  })
  assert_eq(report.readings.map(r => r.passed), [true, true, false])
  assert_eq(report.readings[1].value, 0.0)
}
