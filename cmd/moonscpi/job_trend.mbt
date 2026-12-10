///|
#derive(Eq, Hash)
struct TrendScope {
  selector : BaselineSelector
  pin : String
  dut_firmware : String
}

///|
struct TrendRange {
  mut min : Double
  mut max : Double
  mut samples : Int32
}

///|
struct TrendPoint {
  mut passed : Int32
  mut regressions : Int32
  mut errors : Int32
  readings : Map[(String, String), TrendRange]
}

///|
fn TrendScope::json(self : TrendScope) -> Json {
  let instrument = self.selector.instrument
  Json::object(
    Map([
      ("board_model", Json(self.selector.board_model)),
      ("hardware_revision", Json(self.selector.hardware_revision)),
      ("dut_firmware", Json(self.dut_firmware)),
      ("manufacturer", Json(instrument.manufacturer)),
      ("instrument_model", Json(instrument.model)),
      ("instrument_firmware", Json(instrument.firmware)),
      ("baseline_sha256", Json(self.pin)),
    ]),
  )
}

///|
fn TrendPoint::observe(self : TrendPoint, report : @scpi.Report) -> Unit {
  for reading in report.readings {
    let key = (reading.step, reading.unit)
    if self.readings.get(key) is Some(range) {
      if reading.value < range.min {
        range.min = reading.value
      }
      if reading.value > range.max {
        range.max = reading.value
      }
      range.samples += 1
    } else {
      self.readings[key] = {
        min: reading.value,
        max: reading.value,
        samples: 1,
      }
    }
  }
}

///|
fn TrendPoint::json(
  self : TrendPoint,
  order : JobReport,
  index : Int32,
) -> Json {
  let ranges = []
  for key, range in self.readings {
    let (step, unit) = key
    ranges.push(
      Json::object(
        Map([
          ("step", Json(step)),
          ("unit", Json(unit)),
          ("min", Json(range.min)),
          ("max", Json(range.max)),
          ("samples", Json(range.samples)),
        ]),
      ),
    )
  }
  let total = self.passed + self.regressions + self.errors
  Json::object(
    Map([
      ("order", Json(index)),
      ("work_order", Json(order.work_order)),
      ("job_sha256", Json(order.job_sha256)),
      ("passed", Json(self.passed)),
      ("regressions", Json(self.regressions)),
      ("errors", Json(self.errors)),
      ("pass_rate", Json(self.passed.to_double() / total.to_double())),
      ("readings", Json::array(ranges)),
    ]),
  )
}

///|
async fn trend_jobs(paths : ArrayView[String], catalog : String) -> Int32 {
  guard paths.length() >= 2 && paths.length() <= 64 else {
    raise UsageError(
      "job-trend requires 2..64 work orders in chronological order",
    )
  }
  let series : Map[TrendScope, Array[Json]] = Map([])
  let previous : Map[(String, String, String), TrendScope] = Map([])
  let seen : Map[String, Bool] = Map([])
  let issues = []
  for index, path in paths {
    let proof = open_job_proof(path, catalog)
    let work_order = proof.report.work_order
    // Two snapshots of one work order make a meaningful trend after a retest.
    let fingerprint = sha256(json_bytes(proof.report.json())[:])
    guard !seen.contains(fingerprint) else {
      raise UsageError("duplicate work order snapshot: " + path)
    }
    seen[fingerprint] = true
    let points = Map([])
    for group in proof.report.groups {
      let (batch, _) = proof.read_group(group)
      for offset, row in group.boards {
        let scope : TrendScope = {
          selector: group.group.approval.selector,
          pin: group.group.approval.sha256,
          dut_firmware: row.dut.firmware,
        }
        let point = points
          .get(scope)
          .unwrap_or({
            passed: 0,
            regressions: 0,
            errors: 0,
            readings: Map([]),
          })
        points[scope] = point
        let board_key = (
          group.group.id.to_lower(),
          row.board.to_lower(),
          row.dut.serial,
        )
        let change = match previous.get(board_key) {
          Some(prior) if prior != scope =>
            Some(
              if prior.dut_firmware != scope.dut_firmware {
                "dut_firmware_changed"
              } else {
                "approved_baseline_changed"
              },
            )
          _ => None
        }
        previous[board_key] = scope
        for
          reason in [
            change,
            if row.status == 1 {
              Some(row.outcome)
            } else {
              None
            },
          ] {
          if reason is Some(reason) {
            issues.push(
              Json::object(
                Map([
                  ("order", Json(index)),
                  ("work_order", Json(work_order)),
                  ("group", Json(group.group.id)),
                  ("board", Json(row.board)),
                  ("reason", Json(reason)),
                ]),
              ),
            )
          }
        }
        match row.status {
          0 => point.passed += 1
          2 => point.regressions += 1
          _ => point.errors += 1
        }
        if row.status != 1 {
          point.observe(
            batch.plan.evaluate(batch.read_trace(batch.batch.boards[offset])),
          )
        }
      }
    }
    for scope, point in points {
      let sequence = series.get(scope).unwrap_or([])
      sequence.push(point.json(proof.report, index))
      series[scope] = sequence
    }
  }
  let results = []
  for scope, points in series {
    results.push(
      Json::object(
        Map([("scope", scope.json()), ("orders", Json::array(points))]),
      ),
    )
  }
  line(
    Json::object(
      Map([
        ("format", Json("moonscpi-job-trend-v1")),
        ("series", Json::array(results)),
        ("incomparable", Json::array(issues)),
      ]),
    ).stringify(),
  )
  0
}
