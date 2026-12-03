///|
test "E36300 profile emits only single-channel voltage and current queries" {
  let text =
    #|{"name":"bench","profile":"keysight-e36300","steps":[{"kind":"scalar","name":"voltage","query":":meas:volt?","channel":1},{"kind":"scalar","name":"current","query":"MEAS:CURR?","channel":3,"samples":2}]}
  let plan = @moonscpi.Plan::parse(text)
  assert_eq(plan.requests().map(request => request.query), [
    "*IDN?", "MEAS:VOLT? (@1)", "MEAS:CURR? (@3)", "MEAS:CURR? (@3)",
  ])
  for model in ["E36311A", "E36312A", "E36313A"] {
    let identity = "Keysight Technologies," + model + ",SIM,1.0"
    assert_eq(plan.verify_identification(Line(identity)), identity)
  }
  for
    identity in [
      "Keysight Technologies,E3631A,SIM,1.0", "Other,E36312A,SIM,1.0", "Keysight Technologies,E36312AX,SIM,1.0",
      "Keysight Technologies,E36312A,,1.0",
    ] {
    let result = Ok(plan.verify_identification(Line(identity))) catch {
      e => Err(e)
    }
    assert_true(result is Err(@moonscpi.MeasurementError(_)))
  }
}

///|
test "E36300 profile validates the channel and rejects other commands" {
  for
    suffix in [
      "\"query\":\"MEAS:VOLT?\"", "\"query\":\"MEAS:VOLT?\",\"channel\":0", "\"query\":\"MEAS:VOLT?\",\"channel\":4",
      "\"query\":\"MEAS:VOLT?\",\"channel\":1.5", "\"query\":\"MEAS:VOLT?\",\"channel\":\"1;*RST\"",
      "\"query\":\"MEAS:VOLT? (@1)\",\"channel\":1", "\"query\":\"OUTP?\",\"channel\":1",
      "\"query\":\"OUTP ON\",\"channel\":1", "\"query\":\"MEAS:VOLT?\",\"channel\":1,\"unit\":\"A\"",
    ] {
    let input = "{\"name\":\"bench\",\"profile\":\"keysight-e36300\",\"steps\":[{\"kind\":\"scalar\",\"name\":\"v\"," +
      suffix +
      "}]}"
    let result = Ok(@moonscpi.Plan::parse(input[:])) catch { e => Err(e) }
    assert_true(result is Err(@moonscpi.PlanError(_)))
  }
}
