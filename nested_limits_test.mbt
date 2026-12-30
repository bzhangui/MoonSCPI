///|
fn linked_limit(bound : String) -> String {
  (
    $|{"format": "moonscpi-bench-plan-v1", "name": "5 V rail", "max_window_ms": 300, "roles": {"supply": {"name": "Supply terminal", "expected_idn": "MoonSCPI,SimPSU,DEMO,1.0", "configuration_checks": [{"name": "output", "query": "OUTP?", "equals": "1"}], "steps": [{"kind": "scalar", "name": "voltage", "query": "MEAS:VOLT?", "unit": "V", "min": \{bound}}]}, "meter": {"name": "Load terminal", "expected_idn": "MoonSCPI,SimDMM,DEMO,1.0", "configuration_checks": [{"name": "mode", "query": "CONF?", "equals": "VOLT:DC"}, {"name": "range", "query": "RANG?", "min": 9, "max": 11}], "steps": [{"kind": "scalar-list", "name": "voltage", "query": "FETC?", "samples": 3, "unit": "mV"}]}, "scope": {"name": "Load ripple", "expected_idn": "MoonSCPI,SimScope,DEMO,1.0", "configuration_checks": [{"name": "format", "query": "WAV:FORM?", "equals": "BYTE"}], "steps": [{"kind": "waveform", "name": "ripple", "preamble": "WAV:PRE?", "query": "WAV:DATA?", "encoding": "u8", "unit": "V"}]}}, "metrics": [{"name": "drop", "kind": "voltage-drop", "supply": {"role": "supply", "step": "voltage"}, "load": {"role": "meter", "step": "voltage"}, "max_mv": 50, "tolerance_mv": 10}, {"name": "ripple", "kind": "peak-to-peak", "source": {"role": "scope", "step": "ripple"}, "max_mv": 50, "tolerance_mv": 10}]}
  )
}

///|
fn standalone_limit(bound : String) -> String {
  (
    $|{"name": "Supply terminal", "expected_idn": "MoonSCPI,SimPSU,DEMO,1.0", "configuration_checks": [{"name": "output", "query": "OUTP?", "equals": "1"}], "steps": [{"kind": "scalar", "name": "voltage", "query": "MEAS:VOLT?", "unit": "V", "min": \{bound}}]}
  )
}

///|
test "standalone 0.0" {
  let p = standalone_limit("0.0")
  let r = Ok(@moonscpi.Plan::parse(p)) catch { e => Err(e) }
  assert_true(r is Ok(_))
}

///|
test "linked 0.0" {
  let p = linked_limit("0.0")
  let r = Ok(@moonscpi.BenchPlan::parse(p)) catch { e => Err(e) }
  assert_true(r is Ok(_))
}

///|
test "standalone 1e-450" {
  let p = standalone_limit("1e-450")
  let r = Ok(@moonscpi.Plan::parse(p)) catch { e => Err(e) }
  assert_true(r is Err(_))
}

///|
test "linked 1e-450" {
  let p = linked_limit("1e-450")
  let r = Ok(@moonscpi.BenchPlan::parse(p)) catch { e => Err(e) }
  assert_true(r is Err(_))
}

///|
test "standalone -1e-450" {
  let p = standalone_limit("-1e-450")
  let r = Ok(@moonscpi.Plan::parse(p)) catch { e => Err(e) }
  assert_true(r is Err(_))
}

///|
test "linked -1e-450" {
  let p = linked_limit("-1e-450")
  let r = Ok(@moonscpi.BenchPlan::parse(p)) catch { e => Err(e) }
  assert_true(r is Err(_))
}

///|
test "standalone 1e400" {
  let p = standalone_limit("1e400")
  let r = Ok(@moonscpi.Plan::parse(p)) catch { e => Err(e) }
  assert_true(r is Err(_))
}

///|
test "linked 1e400" {
  let p = linked_limit("1e400")
  let r = Ok(@moonscpi.BenchPlan::parse(p)) catch { e => Err(e) }
  assert_true(r is Err(_))
}
