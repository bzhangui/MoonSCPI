///|
/// Only closed, qualified sections get a comparison. Capture and reference
/// failures remain lot-level evidence even when no sample was ever reached.
fn RecoveryLot::incident(self : RecoveryLot) -> Json raise {
  let state = self.state
  guard state.summary is Object(progress) else {
    raise UsageError("invalid progress")
  }
  let fields = Map([
    ("checkpoint", Json(state.checkpoint)),
    ("reason", progress["reason"]),
    ("stopped_at", self.stopped_at.map(s => Json(s)).unwrap_or(Json::null())),
    ("failed_capture", state.failed_capture),
    ("archived_rounds", progress["archived_rounds"]),
    ("status", progress["screen_status"]),
  ])
  if state.stopped && state.cursor is None {
    let inputs = state.diagnostic_inputs
    let first = inputs[0]
    let last = inputs[inputs.length() - 1]
    let checks = []
    for name, rule in self.setup.plan.limits {
      let r = rule.reference(
        first.series.values[name][:],
        last.series.values[name][:],
      )
      checks.push(
        Json::object(
          Map([
            ("metric", Json(name)),
            ("target_mv", Json(rule.target_mv)),
            ("opening_mv", Json(r.before_mv)),
            ("closing_mv", Json(r.after_mv)),
            ("max_bias_mv", Json(rule.max_bias_mv)),
            ("max_shift_mv", Json(rule.max_shift_mv)),
            ("anchor_shift_mv", Json(r.shift_mv)),
            ("outside", Json(r.after_outside)),
            ("shifted", Json(r.shifted)),
          ]),
        ),
      )
    }
    fields["reference_checks"] = Json::array(checks)
    fields["reference_series_status"] = Json(last.status)
    if !state.sections.is_empty() {
      guard state.sections[state.sections.length() - 1] is Object(section) else {
        raise UsageError("invalid held section")
      }
      fields["interval_checks"] = section["checks"]
    }
  }
  Json::object(fields)
}

///|
struct Diagnosis {
  csv : StringBuilder
  alerts : StringBuilder
  summary : StringBuilder
}

///|
fn display_mv(x : Double) -> String {
  if x.abs() > 1.0e9 || (x != 0 && x.abs() < 0.001) {
    x.to_string()
  } else {
    ((x * 1000.0).round() / 1000.0).to_string()
  }
}

///|
/// Diagnostics use the same reconstructed inputs as the screening decision.
/// A peak always links to its own session archive, including after a resume.
fn Diagnosis::reading(
  self : Diagnosis,
  lot : RecoveryLot,
  number : Int32,
  original : String,
  board : String,
  sample : Int32,
  finding : String,
  latest : Bool,
) -> (Json, Bool) raise {
  let slot = recovery_slot(sample)
  let details = Map([
    ("lot", Json(number)),
    ("slot", Json(slot)),
    ("finding", Json(finding)),
    ("latest", Json(latest)),
  ])
  let prefix = [
    original,
    board,
    number.to_string(),
    slot,
    if latest {
      "current"
    } else {
      "history"
    },
    finding,
  ]
  if finding != "PASS" && finding != "REVIEW" {
    self.csv.write_string(prefix.join(",") + ",,,,,,,,,,\n")
    return (Json::object(details), false)
  }
  let plan = lot.setup.plan
  let inputs = lot.state.diagnostic_inputs
  for w in plan.windows {
    if sample < w.first_sample || sample > w.last_sample {
      continue
    }
    guard w.closing < inputs.length() else {
      raise UsageError("unclosed diagnosis window")
    }
    let left = inputs[w.opening]
    let right = inputs[w.closing]
    let input = inputs[w.opening + 1 + sample - w.first_sample]
    guard input.series.policy.board == board &&
      left.status == 0 &&
      right.status == 0 else {
      raise UsageError("unqualified diagnosis window")
    }
    let metrics = []
    let mut watch = false
    let mut failed = input.status != 0
    let failures = []
    let (_, series) = input.series.policy.judge(input.series.values)
    guard series is Array(statistics) else {
      raise UsageError("invalid statistics")
    }
    for entry in statistics {
      if entry is Object(fields) &&
        fields["failed"] is Array(names) &&
        !names.is_empty() {
        failures.push(entry)
      }
    }
    for name, rule in plan.limits {
      let interval = rule.interval(
        inputs[0].series.values[name][:],
        left.series.values[name][:],
        right.series.values[name][:],
      )
      guard !interval.hold else {
        raise UsageError("invalid reference for diagnosis")
      }
      let reference = interval.pair
      let margins = reference.margins(input.series.values[name][:])
      for m in margins {
        if m.level == "OVER" {
          failed = true
        }
        if m.level == "WATCH" {
          watch = true
        }
        let values = Map([
          ("metric", Json(name)),
          ("rule", Json(m.rule)),
          ("delta_mv", Json(m.delta_mv)),
          ("limit_mv", Json(m.limit_mv)),
          ("remaining_mv", Json(m.remaining_mv)),
          ("level", Json(m.level)),
          ("center_mv", Json(reference.center_mv)),
          ("reference_noise_mv", Json(reference.noise_mv)),
        ])
        let mut path = ""
        let mut digest = ""
        if m.peak_round is Some(index) {
          guard input.series.records[index - 1] is Object(record) else {
            raise UsageError("invalid peak record")
          }
          path = round_path(slot, index)
          digest = job_text(record, "sha256", "peak archive")
          values["peak_round"] = Json(index)
          values["archive"] = Json(path)
          values["sha256"] = Json(digest)
        }
        metrics.push(Json::object(values))
        let columns = prefix +
          [
            name,
            m.rule,
            m.delta_mv.to_string(),
            m.limit_mv.to_string(),
            m.remaining_mv.to_string(),
            m.level,
            plan.slot(w.opening),
            plan.slot(w.closing),
            path,
            digest,
          ]
        self.csv.write_string(columns.join(",") + "\n")
        if m.level != "OK" {
          let row = [
            original,
            board,
            number.to_string(),
            slot,
            if latest {
              "current"
            } else {
              "history"
            },
            name,
            m.rule,
            display_mv(m.delta_mv),
            display_mv(m.limit_mv),
            display_mv(m.remaining_mv),
            m.level,
            path,
          ]
          self.alerts.write_string(
            "<tr class=\"" +
            m.level +
            "\"><td>" +
            row.map(xml_escape).join("</td><td>") +
            "</td></tr>\n",
          )
        }
      }
    }
    guard failed == (finding == "REVIEW") else {
      raise UsageError("diagnosis disagrees with screening")
    }
    details["opening"] = Json(plan.slot(w.opening))
    details["closing"] = Json(plan.slot(w.closing))
    details["series_status"] = Json(input.status)
    details["failed_rounds"] = Json::array(input.series.failures)
    details["series_failures"] = Json::array(failures)
    details["margins"] = Json::array(metrics)
    return (Json::object(details), watch)
  }
  raise UsageError("missing sample window")
}

///|
async fn diagnosis_report(
  lots : Array[RecoveryLot],
  rows : Array[@scpi.RecoveryHistory],
  target : String,
  verify : Bool,
) -> Int32 {
  let output : Diagnosis = {
    csv: StringBuilder(),
    alerts: StringBuilder(),
    summary: StringBuilder(),
  }
  output.csv.write_string(
    "original_slot,board,lot,slot,scope,finding,metric,rule,delta_mv,limit_mv,remaining_mv,level,opening,closing,archive,sha256\n",
  )
  let records = []
  let watch = []
  let review = []
  let held = []
  for i, row in rows {
    let slot = recovery_slot(i + 1)
    let history = []
    let mut near = false
    for j, number in row.slots {
      let (entry, warning) = output.reading(
        lots[j],
        j + 1,
        slot,
        row.board,
        number,
        row.observations[j],
        j + 1 == row.slots.length(),
      )
      near = warning
      history.push(entry)
    }
    let advice = match row.decision {
      "HOLD" => {
        held.push(Json(slot))
        "CHECK_BENCH"
      }
      "REVIEW" => {
        review.push(Json(slot))
        "INSPECT_BOARD"
      }
      _ if near => {
        watch.push(Json(slot))
        "WATCH"
      }
      _ => "OK"
    }
    records.push(
      Json::object(
        Map([
          ("original_slot", Json(slot)),
          ("board", Json(row.board)),
          ("decision", Json(row.decision)),
          ("advice", Json(advice)),
          ("history", Json::array(history)),
        ]),
      ),
    )
    let label = [
      slot,
      row.board,
      row.decision,
      advice,
      row.observations.join(" / "),
    ]
    output.summary.write_string(
      "<tr><td>" + label.map(xml_escape).join("</td><td>") + "</td></tr>\n",
    )
  }
  let last = lots[lots.length() - 1]
  let status = if last.state.stopped {
    1
  } else if !review.is_empty() {
    2
  } else {
    0
  }
  guard last.state.verdict == Some(status) else {
    raise UsageError("diagnostic verdict mismatch")
  }
  let incidents = []
  let timeline = StringBuilder()
  for lot in lots {
    incidents.push(lot.incident())
    guard lot.state.summary is Object(progress) &&
      progress["reason"] is String(reason) else {
      raise UsageError("invalid summary")
    }
    let cause = if lot.stopped_at is Some(s) {
      reason + " at " + s
    } else {
      "FINISH"
    }
    timeline.write_string(
      "<li>" +
      xml_escape(cause) +
      " · <code>" +
      lot.state.checkpoint +
      "</code></li>",
    )
  }
  let report = Json::object(
    Map([
      ("format", Json("moonscpi-lot-diagnosis-v1")),
      ("status", Json(status)),
      ("watch_percent", Json(90)),
      ("watch_slots", Json::array(watch)),
      ("review_slots", Json::array(review)),
      ("held_slots", Json::array(held)),
      ("lots", Json::array(incidents)),
      ("rows", Json::array(records)),
    ]),
  )
  let heading =
    #|<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    #|<title>MoonSCPI · Lot diagnosis</title>
    #|<style>body{font:15px/1.45 system-ui;color:#163249;max-width:88rem;margin:2rem auto;padding:0 1rem}
    #|h1{border-top:5px solid #167366;padding-top:.5rem}table{width:100%;border-collapse:collapse}
    #|td,th{padding:.45rem;text-align:left;border-bottom:1px solid #c6d0db}th{background:#eef3f6}
    #|.OVER td:nth-child(11){color:#9e2b15;font-weight:bold}.WATCH td:nth-child(11){color:#8b5000;font-weight:bold}
    #|code,td{overflow-wrap:anywhere}div{overflow:auto}tr,li{break-inside:avoid}@media print{body{font-size:9pt;margin:0}div{overflow:visible}}
    #|</style><main><h1>Lot diagnosis ·
  let body = heading +
    " " +
    ["PASS", "STOP", "REVIEW"][status] +
    "</h1><p>" +
    held.length().to_string() +
    " held · " +
    review.length().to_string() +
    " review · " +
    watch.length().to_string() +
    " near limit (90% or more)</p>" +
    "<div><table><thead><tr><th>Original</th><th>Board</th><th>Decision</th><th>Action</th><th>Observations in order</th></tr></thead><tbody>" +
    output.summary.to_string() +
    "</tbody></table></div><h2>Screening alerts · mV</h2><p>History is retained for traceability. WATCH does not change a pass. See report.json for series failures, capture errors and reference checks.</p>" +
    "<div><table><thead><tr><th>Original</th><th>Board</th><th>Lot</th><th>Slot</th><th>Scope</th><th>Metric</th><th>Rule</th><th>Delta</th><th>Limit</th><th>Margin</th><th>Level</th><th>Peak archive</th></tr></thead><tbody>" +
    output.alerts.to_string() +
    "</tbody></table></div><h2>Lot checkpoints</h2><ol>" +
    timeline.to_string() +
    "</ol></main></html>\n"
  write_lot_outputs(
    [
      ("margins.csv", @utf8.encode(output.csv.to_string()[:])),
      ("diagnosis.html", @utf8.encode(body[:])),
      ("report.json", json_bytes(report)),
    ],
    target,
    verify,
    "diagnosis",
  )
  line(report.stringify())
  status
}
