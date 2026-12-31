///|
fn audit_plan() -> @moonscpi.BenchPlan raise {
  let p =
    #|{"format":"moonscpi-bench-plan-v1","name":"5 V rail","max_window_ms":300,"roles":{"supply":{"name":"Supply terminal","expected_idn":"MoonSCPI,SimPSU,DEMO,1.0","configuration_checks":[{"name":"output","query":"OUTP?","equals":"1"}],"steps":[{"kind":"scalar","name":"voltage","query":"MEAS:VOLT?","unit":"V"}]},"meter":{"name":"Load terminal","expected_idn":"MoonSCPI,SimDMM,DEMO,1.0","configuration_checks":[{"name":"mode","query":"CONF?","equals":"VOLT:DC"},{"name":"range","query":"RANG?","min":9,"max":11}],"steps":[{"kind":"scalar-list","name":"voltage","query":"FETC?","samples":3,"unit":"mV"}]},"scope":{"name":"Load ripple","expected_idn":"MoonSCPI,SimScope,DEMO,1.0","configuration_checks":[{"name":"format","query":"WAV:FORM?","equals":"BYTE"}],"steps":[{"kind":"waveform","name":"ripple","preamble":"WAV:PRE?","query":"WAV:DATA?","encoding":"u8","unit":"V"}]}},"metrics":[{"name":"drop","kind":"voltage-drop","supply":{"role":"supply","step":"voltage"},"load":{"role":"meter","step":"voltage"},"max_mv":50,"tolerance_mv":10},{"name":"ripple","kind":"peak-to-peak","source":{"role":"scope","step":"ripple"},"max_mv":50,"tolerance_mv":10}]}
  @moonscpi.BenchPlan::parse(p)
}

///|
// V source, buffered mV meter, and two-point BYTE waveform.
fn rail_report(
  p : @moonscpi.BenchPlan,
  supply_hex : String,
  meter_hex : String,
  preamble_hex : String,
  block_hex : String,
  archived~ : Bool = false,
) -> @moonscpi.BenchReport raise {
  let supply =
    $|{"role":"supply","trace":{"format":"moonscpi-trace-v1","exchanges":[{"query":"*IDN?","mode":"text","wire_hex":"4d6f6f6e534350492c53696d5053552c44454d4f2c312e300a"},{"query":"OUTP?","mode":"text","wire_hex":"310a"},{"query":"MEAS:VOLT?","mode":"text","wire_hex":"\{supply_hex}"}],"failure":null},"window":{"started_ms":2,"finished_ms":2}}
  let meter =
    $|{"role":"meter","trace":{"format":"moonscpi-trace-v1","exchanges":[{"query":"*IDN?","mode":"text","wire_hex":"4d6f6f6e534350492c53696d444d4d2c44454d4f2c312e300a"},{"query":"CONF?","mode":"text","wire_hex":"564f4c543a44430a"},{"query":"RANG?","mode":"text","wire_hex":"31300a"},{"query":"FETC?","mode":"text","wire_hex":"\{meter_hex}"}],"failure":null},"window":{"started_ms":2,"finished_ms":2}}
  let scope =
    $|{"role":"scope","trace":{"format":"moonscpi-trace-v1","exchanges":[{"query":"*IDN?","mode":"text","wire_hex":"4d6f6f6e534350492c53696d53636f70652c44454d4f2c312e300a"},{"query":"WAV:FORM?","mode":"text","wire_hex":"425954450a"},{"query":"WAV:PRE?","mode":"text","wire_hex":"\{preamble_hex}"},{"query":"WAV:DATA?","mode":"block-lf","wire_hex":"\{block_hex}"}],"failure":null},"window":{"started_ms":2,"finished_ms":3}}
  let captures = [
    @moonscpi.BenchCapture::parse(supply),
    @moonscpi.BenchCapture::parse(meter),
    @moonscpi.BenchCapture::parse(scope),
  ]
  if archived {
    p.evaluate_legacy_archive(captures)
  } else {
    p.evaluate(captures)
  }
}

///|
test "mixed-unit drop at 50 mV" {
  assert_eq(
    rail_report(
      audit_plan(),
      "352e3030310a",
      "343935312c343935312c343935310a",
      "302c302c322c312c302e3030312c302c302c302e30312c302c3130300a",
      "23313264670a",
    ).status,
    0,
  )
}

///|
test "mixed-unit drop at 49 mV" {
  assert_eq(
    rail_report(
      audit_plan(),
      "352e3030310a",
      "343935322c343935322c343935320a",
      "302c302c322c312c302e3030312c302c302c302e30312c302c3130300a",
      "23313264670a",
    ).status,
    0,
  )
}

///|
test "mixed-unit drop at 51 mV" {
  assert_eq(
    rail_report(
      audit_plan(),
      "352e3030310a",
      "343935302c343935302c343935300a",
      "302c302c322c312c302e3030312c302c302c302e30312c302c3130300a",
      "23313264670a",
    ).status,
    2,
  )
}

///|
test "ripple at 50 mV with 0.1 V origin" {
  assert_eq(
    rail_report(
      audit_plan(),
      "352e3030300a",
      "343938302c343938302c343938300a",
      "302c302c322c312c302e3030312c302c302c302e30312c302e312c3130300a",
      "23313264690a",
    ).status,
    0,
  )
}

///|
test "ripple above 50 mV with offset" {
  assert_eq(
    rail_report(
      audit_plan(),
      "352e3030300a",
      "343938302c343938302c343938300a",
      "302c302c322c312c302e3030312c302c302c302e30312c302e312c3130300a",
      "233132646a0a",
    ).status,
    2,
  )
}

///|
test "ripple at 50 mV with zero origin" {
  assert_eq(
    rail_report(
      audit_plan(),
      "352e3030300a",
      "343938302c343938302c343938300a",
      "302c302c322c312c302e3030312c302c302c302e30312c302c3130300a",
      "23313264690a",
    ).status,
    0,
  )
}

///|
test "tolerance inside" {
  let p = audit_plan()
  assert_eq(
    p.compare(
      rail_report(
        p, "352e3030300a", "343938302c343938302c343938300a", "302c302c322c312c302e3030312c302c302c302e30312c302c3130300a",
        "23313264670a",
      ),
      rail_report(
        p, "352e3030300a", "343937312c343937312c343937310a", "302c302c322c312c302e3030312c302c302c302e30312c302c3130300a",
        "23313264670a",
      ),
    ).0,
    0,
  )
}

///|
test "tolerance exact" {
  let p = audit_plan()
  assert_eq(
    p.compare(
      rail_report(
        p, "352e3030300a", "343938302c343938302c343938300a", "302c302c322c312c302e3030312c302c302c302e30312c302c3130300a",
        "23313264670a",
      ),
      rail_report(
        p, "352e3030300a", "343937302c343937302c343937300a", "302c302c322c312c302e3030312c302c302c302e30312c302c3130300a",
        "23313264670a",
      ),
    ).0,
    0,
  )
}

///|
test "tolerance outside" {
  let p = audit_plan()
  assert_eq(
    p.compare(
      rail_report(
        p, "352e3030300a", "343938302c343938302c343938300a", "302c302c322c312c302e3030312c302c302c302e30312c302c3130300a",
        "23313264670a",
      ),
      rail_report(
        p, "352e3030300a", "343936392c343936392c343936390a", "302c302c322c312c302e3030312c302c302c302e30312c302c3130300a",
        "23313264670a",
      ),
    ).0,
    2,
  )
}

///|
test "unchanged capture should compare stable under two passing limits" {
  let first =
    #|{  "name": "台架试验",  "steps": [    {      "kind": "waveform",      "query": ":WAV:DATA?",      "preamble": ":WAV:PRE?",      "name": "CH1",      "encoding": "u8",      "unit": "V",      "terminator": "lf",      "min": 4.9,      "max": 5.1    }  ]}
  let second =
    #|{  "name": "台架试验",  "steps": [    {      "kind": "waveform",      "query": ":WAV:DATA?",      "preamble": ":WAV:PRE?",      "name": "CH1",      "encoding": "u8",      "unit": "V",      "terminator": "lf",      "min": 4.9,      "max": 5.2    }  ]}
  let raw =
    #|{"format":"moonscpi-trace-v1","exchanges":[{"query":"*IDN?","mode":"text","wire_hex":"41434d452c444d4d2c312c310d0a"},{"query":":WAV:PRE?","mode":"text","wire_hex":"302c302c352c312c302e3030312c302c302c302e30312c342e392c3130300d0a"},{"query":":WAV:DATA?","mode":"block-lf","wire_hex":"23313564696e73780a"}],"failure":null}
  let a = @moonscpi.Plan::parse(first)
  let b = @moonscpi.Plan::parse(second)
  let t = @moonscpi.Trace::parse(raw)
  let x = a.evaluate(t)
  let y = b.evaluate(t)
  assert_eq(x.status(), 0)
  assert_eq(y.status(), 0)
  let diff = a.compare_readings(
    b,
    x.readings[:],
    y.readings[:],
    @moonscpi.Tolerances::exact(),
  )
  assert_eq(diff.stable, 5)
}

///|
test "480 bench gates across both old and current calculation modes" {
  let plan = audit_plan()
  fn reports(archived : Bool) -> Array[@moonscpi.BenchReport] raise {
    let results = []
    for drop in 0..<=50 {
      let mut digits = ""
      for c in (5000 - drop).to_string() {
        digits = digits + "3" + c.to_string()
      }
      let readings = digits + "2c" + digits + "2c" + digits + "0a"
      results.push(
        rail_report(
          plan,
          "352e3030300a",
          readings,
          "302c302c322c312c302e3030312c302c302c302e30312c302c3130300a",
          "23313264670a",
          archived~,
        ),
      )
    }
    results
  }
  let sets = [reports(true), reports(false)]
  for before in sets {
    for after in sets {
      for i in 0..<40 {
        for delta in [9, 10, 11] {
          let (status, _) = plan.compare(before[i], after[i + delta])
          assert_eq(status, if delta > 10 { 2 } else { 0 })
        }
      }
    }
  }
}
