///|
test "serial settings and resource ownership are independent" {
  let ep = @moonscpi.Endpoint::parse(
    (
      #|{"transport":"serial","device":"COM23","baud_rate":115200,"data_bits":7,"stop_bits":2,"parity":"even","flow":"hardware","terminator":"cr"}
    ),
  )
  let other = @moonscpi.Endpoint::parse(
    (
      #|{"transport":"serial","device":"COM23"}
    ),
  )
  assert_eq(ep.key(), other.key())
  assert_eq(ep.ending, "\r")
  assert_eq([ep.bits, ep.stops, ep.baud, ep.parity, ep.flow], [
    7, 2, 115200, 2, 2,
  ])
  assert_false(ep.simulated())
}

///|
test "reject malformed serial paths and bridge commands" {
  for
    raw in [
      "{\"transport\":\"serial\",\"device\":\"/dev/pts/../../etc\"}", "{\"transport\":\"serial\",\"device\":\"COM03\"}",
      "{\"transport\":\"serial\",\"device\":\"COM2\",\"parity\":\"oops\"}", "{\"transport\":\"serial\",\"device\":\"COM2\",\"baud_rate\":1}",
      "{\"host\":\"localhost\",\"port\":1,\"data_bits\":7}", "{\"transport\":\"visa\",\"host\":\"localhost\",\"port\":1,\"resource\":\"GPIB0::1::INSTR\\n*RST\"}",
      "{\"transport\":\"visa\",\"host\":\"localhost\",\"port\":1,\"resource\":\"TCPIP0::1::INSTR\"}",
    ] {
    let result = Ok(@moonscpi.Endpoint::parse(raw[:])) catch { e => Err(e) }
    assert_true(result is Err(_))
  }
}

///|
test "custom query schema binds the exact model and unit" {
  let plan = @moonscpi.Plan::parse(
    (
      #|{"name":"external","profile":{"format":"moonscpi-profile-v1","manufacturer":"Example","model":"Lab1","queries":[{"query":"TEMP?","unit":"C"}]},"steps":[{"kind":"scalar","name":"case","query":"TEMP?"}]}
    ),
  )
  let requests = plan.requests()
  let result = plan.evaluate({
    exchanges: [
      { request: requests[0], bytes: b"Example,Lab1,1,2\n", },
      { request: requests[1], bytes: b"25\n", },
    ],
    failure: None,
  })
  assert_eq(result.readings[0].unit, "C")
  let bad = Ok(plan.verify_identification(Line("Example,Lab11,1,2"))) catch {
    e => Err(e)
  }
  assert_true(bad is Err(_))
  assert_false(plan.retry_safe())
}

///|
test "Keithley numeric mode units, RIGOL byte origin and BK power" {
  for
    (query, unit) in [
      ("MEAS:VOLT:DC?", "V"),
      ("MEAS:CURR:DC?", "A"),
      ("MEAS:RES?", "Ohm"),
      ("READ?", "V"),
    ] {
    let text = "{\"name\":\"v\",\"profile\":\"keithley-2000\",\"steps\":[{\"kind\":\"scalar\",\"name\":\"v\",\"query\":\"" +
      query +
      "\"}]}"
    let p = @moonscpi.Plan::parse(text[:])
    let req = p.requests()
    let result = p.evaluate({
      exchanges: [
        {
          request: req[0],
          bytes: b"KEITHLEY INSTRUMENTS INC.,MODEL 2000,1,2\n",
        },
        { request: req[1], bytes: b"+1E-3\n", },
      ],
      failure: None,
    })
    assert_eq(result.readings[0].unit, unit)
    assert_false(p.retry_safe())
  }
  let p = @moonscpi.Plan::parse(
    (
      #|{"name":"s","profile":"rigol-ds1000z","steps":[{"kind":"waveform","name":"v","preamble":":WAV:PRE?","query":":WAV:DATA?","encoding":"u8","unit":"V"}]}
    ),
  )
  let req = p.requests()
  let report = p.evaluate({
    exchanges: [
      { request: req[0], bytes: b"RIGOL TECHNOLOGIES,DS1054Z,A,B\n", },
      { request: req[1], bytes: b"0,0,2,1,1,0,0,0.5,2,8\n", },
      { request: req[2], bytes: b"#12\x09\x0b\n", },
    ],
    failure: None,
  })
  assert_eq(report.readings.map(r => r.value), [-0.5, 0.5])
  let load = @moonscpi.Plan::parse(
    (
      #|{"name":"load","profile":"bk-8600","expected_idn":"B&K Precision,8600,A,B","steps":[{"kind":"scalar","name":"power","query":"MEAS:POW?"}]}
    ),
  )
  assert_true(load.retry_safe())
}
