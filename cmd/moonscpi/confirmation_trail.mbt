///|
enum TrailAction {
  Status
  Resume(String, String, String)
  Export(String, Bool)
}

///|
/// Keep the digest of every previous attempt, even if no new sample qualified.
fn ConfirmationPlan::continuation(
  self : ConfirmationPlan,
  runs : Array[RecoveryLot],
  pending : Array[@scpi.ConfirmationTask],
) -> (String, Array[@scpi.ConfirmationTask]) {
  let key = Json::array([
    Json("moonscpi-confirm-resume-v1"),
    Json(self.binding),
    Json::array(runs.map(r => Json(r.state.checkpoint))),
    Json::array(pending.map(t => Json(t.original_sample))),
  ])
  (sha256(json_bytes(key)[:]), pending)
}

///|
/// Verify both histories while holding the source and attempt locks. The first
/// attempt may be from 0.27. Later attempts must bind the exact unresolved queue.
async fn confirmation_trail(
  args : ArrayView[String],
  mode : String,
  action : TrailAction,
) -> Int32 {
  let mut split = -1
  for i, arg in args {
    if arg == "--runs" {
      guard split == -1 else { raise UsageError("duplicate --runs") }
      split = i
    }
  }
  guard split >= 2 && split % 2 == 0 else {
    raise UsageError("provide source pairs before --runs")
  }
  let pairs = args[split + 1:]
  guard pairs.length() >= 2 && pairs.length() <= 18 && pairs.length() % 2 == 0 else {
    raise UsageError("expected one to nine confirmation pairs after --runs")
  }
  let locks = []
  defer close_lots(locks)
  let (sources, rows) = load_lot_history(args[:split], locks, diagnose=true)
  let plan = confirmation_plan(sources, rows, mode)
  let setup = sources[0].setup
  let mut expected = plan.screen(setup)
  let mut after = sources[sources.length() - 1].state.last_time
  let runs : Array[RecoveryLot] = []
  let findings : Array[Array[String]] = []
  let details : Array[Array[Json]] = []
  let mut pending = plan.tasks
  let mut history : Array[@scpi.ConfirmationHistory] = []
  for i in 0..<(pairs.length() / 2) {
    guard !pending.is_empty() else {
      raise UsageError("confirmation already complete")
    }
    let folder = pairs[2 * i]
    let pin = pairs[2 * i + 1]
    guard !runs.iter().any(r => r.state.checkpoint == pin) &&
      !sources.iter().any(r => r.state.checkpoint == pin) else {
      raise UsageError("duplicate confirmation checkpoint")
    }
    locks.push(lock_workbench(folder, create=false))
    let run = recovery_lot(folder, pin, source=false, diagnose=true)
    guard run.setup.raw == expected &&
      run.setup.template_pin == setup.template_pin &&
      run.setup.earliest == after &&
      run.rows.length() == pending.length() else {
      raise UsageError("confirmation ancestry or schedule mismatch")
    }
    for earlier in sources + runs {
      earlier.setup.baseline.check_replacement(run.setup.baseline)
    }
    let values = []
    let records = []
    for j, task in pending {
      let row = run.rows[j]
      guard row.board == task.board && row.sample == j + 1 else {
        raise UsageError("confirmation board or position mismatch")
      }
      let (detail, finding) = confirmation_reading(
        run,
        i + 1,
        task.original_sample,
        j + 1,
        task.board,
        row.original,
      )
      values.push(finding)
      records.push(detail)
    }
    runs.push(run)
    findings.push(values)
    details.push(records)
    history = @scpi.confirmation_history(plan.tasks[:], findings[:])
    pending = history.filter(h => h.next_sample is Some(_)).map(h => h.task)
    guard run.state.stopped == !pending.is_empty() else {
      raise UsageError("inconsistent confirmation stop")
    }
    after = run.state.last_time
    if !pending.is_empty() {
      expected = plan.screen(
        setup,
        continuation=Some(plan.continuation(runs, pending)),
      )
    }
  }
  if action is Resume(path, approved, target) {
    guard !pending.is_empty() else {
      raise UsageError("confirmation already complete")
    }
    guard runs.length() < 9 else {
      raise UsageError("eight confirmation resumptions reached")
    }
    let ready = pinned_lot_file(path, approved, 8388608)
    let proof = parse_ready(ready)
    for earlier in sources + runs {
      earlier.setup.baseline.check_replacement(proof)
    }
    let template = pinned_lot_file(
      args[0] + "/template.json",
      setup.template_pin,
      65536,
    )
    return create_lot(target, ready, json_bytes(expected), template, after)
  }
  plan.trail_report(setup, runs, history, details, pending, action)
}

///|
async fn ConfirmationPlan::trail_report(
  self : ConfirmationPlan,
  setup : LotSetup,
  runs : Array[RecoveryLot],
  history : Array[@scpi.ConfirmationHistory],
  details : Array[Array[Json]],
  pending : Array[@scpi.ConfirmationTask],
  action : TrailAction,
) -> Int32 {
  let review = []
  let watch = []
  let held = []
  let results = []
  let csv = StringBuilder()
  let table = StringBuilder()
  csv.write_string(
    "original_slot,board,trigger,attempt,slot,finding,outcome,next_slot\n",
  )
  let can_resume = !pending.is_empty() && runs.length() < 9
  for h in history {
    let task = h.task
    let original = recovery_slot(task.original_sample)
    let latest = h.observations[h.observations.length() - 1]
    if latest == "REVIEW" {
      review.push(Json(original))
    }
    if latest == "WATCH" {
      watch.push(Json(original))
    }
    if h.next_sample is Some(_) {
      held.push(Json(original))
    }
    let next = if can_resume && h.next_sample is Some(n) {
      recovery_slot(n)
    } else {
      ""
    }
    let observations = []
    let route = []
    for j, n in h.slots {
      let reading = h.observations[j]
      let slot = recovery_slot(n)
      let fields = [
        original,
        task.board,
        task.trigger,
        (j + 1).to_string(),
        slot,
        reading,
        task.outcome(reading),
        if j + 1 == h.slots.length() {
          next
        } else {
          ""
        },
      ]
      csv.write_string(fields.join(",") + "\n")
      route.push((j + 1).to_string() + " / " + slot + " / " + reading)
      observations.push(
        Json::object(
          Map([
            ("attempt", Json(j + 1)),
            ("slot", Json(slot)),
            ("finding", Json(reading)),
            ("detail", details[j][n - 1]),
          ]),
        ),
      )
    }
    results.push(
      Json::object(
        Map([
          ("original_slot", Json(original)),
          ("board", Json(task.board)),
          ("trigger", Json(task.trigger)),
          ("before", self.original[task.original_sample - 1]),
          ("history", Json::array(observations)),
          ("latest", Json(latest)),
          ("outcome", Json(h.outcome)),
          ("next_slot", if next == "" { Json::null() } else { Json(next) }),
        ]),
      ),
    )
    let row = [
      original,
      task.board,
      task.trigger,
      route.join(" → "),
      h.outcome,
      next,
    ]
    table.write_string(
      "<tr><td>" + row.map(xml_escape).join("</td><td>") + "</td></tr>\n",
    )
  }
  let status = if !held.is_empty() {
    1
  } else if !review.is_empty() {
    2
  } else {
    0
  }
  let decision = if can_resume {
    "RECHECK_BENCH"
  } else if status == 1 {
    "LIMIT"
  } else if status == 2 {
    "REVIEW"
  } else {
    "PASS"
  }
  let order = if can_resume {
    confirmation_order(pending, setup.plan.order[0].board, self.rounds)
  } else {
    []
  }
  let sheet = StringBuilder()
  sheet.write_string("slot,board,original_slot,rounds\n")
  for item in order {
    guard item is Object(f) else {
      raise UsageError("invalid confirmation step")
    }
    let origin = if f.get("original_slot") is Some(String(s)) { s } else { "" }
    sheet.write_string(
      [
        job_text(f, "slot", "step"),
        job_text(f, "board", "step"),
        origin,
        self.rounds.to_string(),
      ].join(",") +
      "\n",
    )
  }
  let incidents = []
  let timeline = StringBuilder()
  let mut archived = 0
  for run in runs {
    let incident = run.incident()
    incidents.push(incident)
    guard incident is Object(f) &&
      f["archived_rounds"] is Number(n, repr=_) &&
      f["reason"] is String(reason) else {
      raise UsageError("invalid confirmation event")
    }
    archived += n.to_int()
    let cause = if run.stopped_at is Some(slot) {
      reason + " at " + slot
    } else {
      "FINISH"
    }
    timeline.write_string(
      "<li>" +
      xml_escape(cause) +
      " · <code>" +
      run.state.checkpoint +
      "</code></li>",
    )
  }
  let next_rounds = order.length() * self.rounds
  let summary = self.summary()
  summary["format"] = Json("moonscpi-confirmation-trail-v1")
  summary["status"] = Json(status)
  summary["action"] = Json(decision)
  summary["attempts"] = Json::array(incidents)
  summary["archived_rounds"] = Json(archived)
  summary["next_rounds"] = Json(next_rounds)
  summary["next_order"] = Json::array(order)
  summary["rows"] = Json::array(results)
  summary["unresolved_slots"] = Json::array(held)
  summary["review_slots"] = Json::array(review)
  summary["watch_slots"] = Json::array(watch)
  let result = Json::object(summary)
  if action is Export(target, verify) {
    let head =
      #|<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
      #|<title>MoonSCPI · Confirmation handover</title>
      #|<style>body{font:15px/1.5 system-ui;color:#163249;max-width:85rem;margin:2rem auto;padding:0 1rem}h1{border-top:5px solid #167366}table{width:100%;border-collapse:collapse}td,th{padding:.5rem;text-align:left;border-bottom:1px solid #cad6dd}th{background:#edf3f4}div{overflow:auto}code{overflow-wrap:anywhere}li,tr{break-inside:avoid}@media print{body{font-size:9pt}div{overflow:visible}}</style>
      #|<main><h1>Confirmation ·
    let page = head +
      " " +
      decision +
      "</h1><p>" +
      archived.to_string() +
      " rounds recorded · " +
      held.length().to_string() +
      " unresolved · " +
      review.length().to_string() +
      " review · " +
      watch.length().to_string() +
      " watch · " +
      next_rounds.to_string() +
      " rounds scheduled</p><div><table><thead><tr><th>Original</th><th>Board</th><th>Trigger</th><th>Attempt / position / finding</th><th>Outcome</th><th>Next</th></tr></thead><tbody>" +
      table.to_string() +
      "</tbody></table></div><h2>Attempts</h2><ol>" +
      timeline.to_string() +
      "</ol><p>Only selected positions are shown. Use next.csv for the full reference and board order.</p></main></html>\n"
    write_lot_outputs(
      [
        ("report.json", json_bytes(result)),
        ("history.csv", @utf8.encode(csv.to_string()[:])),
        ("next.csv", @utf8.encode(sheet.to_string()[:])),
        ("handover.html", @utf8.encode(page[:])),
      ],
      target,
      verify,
      "confirmation trail",
    )
  }
  line(result.stringify())
  status
}
