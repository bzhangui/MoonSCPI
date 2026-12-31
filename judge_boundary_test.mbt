///|
// Independent captures, same sixteen BYTE codes, changing only the time preamble.
fn judge_axis(left : Bytes, right : Bytes, stable : Int32) -> Unit raise {
  let spec =
    #|{"name":"time axis","steps":[{"name":"scope","kind":"waveform","preamble":"WAV:PRE?","query":"WAV:DATA?","encoding":"u8","unit":"V","terminator":"lf"}]}
  let plan = @moonscpi.Plan::parse(spec)
  let commands = plan.requests()
  fn read(header : Bytes) -> @moonscpi.Report raise {
    plan.evaluate({
      exchanges: [
        { request: commands[0], bytes: b"ACME,SCOPE,01,1\n", },
        { request: commands[1], bytes: header, },
        { request: commands[2], bytes: b"#216defghijklmnopqrs\n", },
      ],
      failure: None,
    })
  }
  let a = read(left)
  let b = read(right)
  assert_eq(a.status(), 0)
  assert_eq(b.status(), 0)
  let diff = plan.compare_readings(
    plan,
    a.readings[:],
    b.readings[:],
    @moonscpi.Tolerances::exact(),
  )
  assert_eq(diff.stable, stable)
  assert_eq(diff.incomparable, 16 - stable)
}

///|
test "same decimal time axis" {
  judge_axis(
    b"0,0,16,1,0.000001,0,-1,0.01,4.9,100\n", b"0,0,16,1,0.000001,0.000001,0,0.01,4.9,100\n",
    16,
  )
}

///|
test "same axis with cancellation" {
  judge_axis(
    b"0,0,16,1,0.000001,0.000001,0,0.01,4.9,100\n", b"0,0,16,1,0.000001,0.001,999,0.01,4.9,100\n",
    16,
  )
}

///|
test "different origins" {
  judge_axis(
    b"0,0,16,1,0.000001,0.000001,0,0.01,4.9,100\n", b"0,0,16,1,0.000001,0.000001000001,0,0.01,4.9,100\n",
    0,
  )
}

///|
test "identical control" {
  judge_axis(
    b"0,0,16,1,0.000001,0.000001,0,0.01,4.9,100\n", b"0,0,16,1,0.000001,0.000001,0,0.01,4.9,100\n",
    16,
  )
}

///|
test "different sampling intervals" {
  judge_axis(
    b"0,0,16,1,0.000000001,1798600000,0,0.01,4.9,100\n", b"0,0,16,1,0.000000002,1798600000,0,0.01,4.9,100\n",
    1,
  )
}

///|
test "different trigger references" {
  judge_axis(
    b"0,0,16,1,0.000000001,1798600000,0,0.01,4.9,100\n", b"0,0,16,1,0.000000001,1798600000,1,0.01,4.9,100\n",
    0,
  )
}

///|
test "different intervals control" {
  judge_axis(
    b"0,0,16,1,0.000000001,0,0,0.01,4.9,100\n", b"0,0,16,1,0.000000002,0,0,0.01,4.9,100\n",
    1,
  )
}

///|
fn judge_limit(raw : String, accepted : Bool) -> Unit raise {
  let rule =
    $|{"format":"moonscpi-series-v1","board":"RailBoard-001","rounds":5,"interval_ms":0,"limits":{"drop":{"max_span_mv":\{raw},"max_abs_drift_mv":3,"max_stddev_mv":2},"ripple":{"max_span_mv":5,"max_abs_drift_mv":3,"max_stddev_mv":2}}}
  let plan = audit_plan()
  let result = Ok(plan.series_policy(rule)) catch { e => Err(e) }
  assert_eq(result is Ok(_), accepted)
}

///|
test "series validation zero" {
  judge_limit("0", true)
}

///|
test "series validation negative" {
  judge_limit("-1", false)
}

///|
test "series validation negative underflow" {
  judge_limit("-1e-450", false)
}

///|
test "series validation positive underflow" {
  judge_limit("1e-450", false)
}

///|
test "series validation overflow" {
  judge_limit("1e400", false)
}

///|
test "series validation positive" {
  judge_limit("0.0001", true)
}

///|
test "all series thresholds and interval reject nonzero values rounded to zero" {
  let plan = audit_plan()
  for key in ["interval_ms", "max_span_mv", "max_abs_drift_mv", "max_stddev_mv"] {
    for number in ["-1e-450", "1e-450"] {
      let interval = if key == "interval_ms" { number } else { "0" }
      fn field(k : String) -> String {
        if k == key {
          number
        } else {
          "1"
        }
      }
      let rule =
        $|{"format":"moonscpi-series-v1","board":"A","rounds":2,"interval_ms":\{interval},"limits":{"drop":{"max_span_mv":\{field("max_span_mv")},"max_abs_drift_mv":\{field("max_abs_drift_mv")},"max_stddev_mv":\{field("max_stddev_mv")}},"ripple":{"max_span_mv":1,"max_abs_drift_mv":1,"max_stddev_mv":1}}}
      let result = Ok(plan.series_policy(rule)) catch { e => Err(e) }
      assert_true(result is Err(_))
    }
  }
}

///|
fn judge_board() -> Map[String, Json] {
  Map([
    ("id", Json("A")),
    ("archive", Json("board-A")),
    ("identity", Json("ACME,SCOPE,01,1")),
    ("status", Json(0)),
    ("failure", Json::null()),
    ("readings", Json(16)),
    ("out_of_range", Json(0)),
  ])
}

///|
fn judge_marker() -> Map[String, Json] {
  Map([
    ("format", Json("moonscpi-batch-v1")),
    ("name", Json("judge")),
    ("started_unix_ms", Json(10)),
    ("finished_unix_ms", Json(20)),
    ("passed", Json(1)),
    ("errors", Json(0)),
    ("out_of_range", Json(0)),
    ("status", Json(0)),
    ("boards", Json::array([Json::object(judge_board())])),
  ])
}

///|
fn marker_accepted(
  marker : Map[String, Json],
  start : Int32,
  finish : Int32,
) -> Bool raise {
  let source =
    #|{"name":"judge","boards":[{"id":"A","host":"127.0.0.1","port":5025}]}
  let batch = @moonscpi.Batch::parse(source)
  let session = Map([
    ("started_unix_ms", Json(start)),
    ("finished_unix_ms", Json(finish)),
  ])
  try {
    let proof = batch.validate_summary(marker)
    proof.verify_result("A", Json::object(judge_board()), session)
    true
  } catch {
    _ => false
  }
}

///|
test "batch aggregate, name and completion interval must agree with sessions" {
  assert_true(marker_accepted(judge_marker(), 10, 20))
  for
    pair in [
      ("passed", Json(-1)),
      ("status", Json(2)),
      ("name", Json("other")),
      ("started_unix_ms", Json(21)),
      ("out_of_range", Json(1)),
      ("errors", Json(1)),
    ] {
    let fields = judge_marker()
    fields[pair.0] = pair.1
    assert_false(marker_accepted(fields, 11, 19))
  }
  let missing = judge_marker()
  missing.remove("passed")
  assert_false(marker_accepted(missing, 11, 19))
  for times in [(9, 12), (12, 21), (14, 13)] {
    assert_false(marker_accepted(judge_marker(), times.0, times.1))
  }
}

///|
test "batch board identity, count, failure and verdict come from replay" {
  for
    pair in [
      ("identity", Json("OTHER,DMM,1,2")),
      ("readings", Json(0)),
      ("out_of_range", Json(1)),
      ("failure", Json("lost")),
      ("status", Json(2)),
      ("id", Json("X")),
    ] {
    let row = judge_board()
    row[pair.0] = pair.1
    let fields = judge_marker()
    fields["boards"] = Json::array([Json::object(row)])
    assert_false(marker_accepted(fields, 11, 19))
  }
}

///|
test "batch verification restores the exact voltage rule of the writer" {
  let spec =
    #|{"name":"versioned","steps":[{"name":"scope","kind":"waveform","preamble":"WAV:PRE?","query":"WAV:DATA?","encoding":"u8","unit":"V","terminator":"lf","max":5.1}]}
  let plan = @moonscpi.Plan::parse(spec)
  let requests = plan.requests()
  let trace : @moonscpi.Trace = {
    exchanges: [
      { request: requests[0], bytes: b"LAB,SCOPE,SN,1.0\n", },
      { request: requests[1], bytes: b"0,0,1,1,0.01,0,0,0.01,4.9,100\n", },
      { request: requests[2], bytes: b"#11x\n", },
    ],
    failure: None,
  }
  let original = plan.evaluate_original_archive(trace)
  assert_eq(original.status(), 2)
  assert_eq(original.readings[0].value, 5.1000000000000005)
  for
    result in [
      plan.evaluate_legacy_archive(trace),
      plan.evaluate_v293_archive(trace),
      plan.evaluate(trace),
    ] {
    assert_eq(result.status(), 0)
    assert_eq(result.readings[0].value, 5.1)
  }
}
