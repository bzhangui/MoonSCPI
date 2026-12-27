///|
enum ConfirmationAction {
  Preview
  Start(String, String, String)
  Report(String, String, String, Bool)
}

///|
struct ConfirmationPlan {
  mode : String
  pins : Array[Json]
  binding : String
  tasks : Array[@scpi.ConfirmationTask]
  original : Array[Json]
  order : Array[Json]
  rounds : Int32
}

///|
/// The same reconstruction supplies both the diagnostic report and the
/// comparison. No materialized report or operator-edited sheet is trusted.
fn confirmation_reading(
  lot : RecoveryLot,
  number : Int32,
  original : Int32,
  sample : Int32,
  board : String,
  finding : String,
) -> (Json, String) raise {
  let sink : Diagnosis = {
    csv: StringBuilder(),
    alerts: StringBuilder(),
    summary: StringBuilder(),
  }
  let (detail, near) = sink.reading(
    lot,
    number,
    recovery_slot(original),
    board,
    sample,
    finding,
    true,
  )
  (detail, if finding == "PASS" && near { "WATCH" } else { finding })
}

///|
fn confirmation_plan(
  lots : Array[RecoveryLot],
  rows : Array[@scpi.RecoveryHistory],
  mode : String,
) -> ConfirmationPlan raise {
  guard mode == "review" || mode == "alerts" else {
    raise UsageError("confirmation mode must be review or alerts")
  }
  guard !lots[lots.length() - 1].state.stopped else {
    raise UsageError("recover stopped lot before confirmation")
  }
  guard lots[0].setup.raw is Object(fields) &&
    !fields.contains("confirmation_of") else {
    raise UsageError("use original screening, not a confirmation")
  }
  let findings = []
  let original = []
  for i, row in rows {
    let j = row.slots.length() - 1
    let (detail, finding) = confirmation_reading(
      lots[j],
      j + 1,
      i + 1,
      row.slots[j],
      row.board,
      row.decision,
    )
    findings.push(finding)
    original.push(detail)
  }
  let tasks = @scpi.confirmation_queue(
    rows.map(r => r.board)[:],
    findings[:],
    include_watch=mode == "alerts",
  )
  let pins = lots.map(l => Json(l.state.checkpoint))
  let key = Json::array([
    Json("moonscpi-confirmation-v1"),
    Json(mode),
    Json::array(pins),
    Json::array(tasks.map(t => Json(t.original_sample))),
  ])
  let binding = sha256(json_bytes(key)[:])
  let rounds = lots[0].setup.policy.rounds
  let order = confirmation_order(
    tasks,
    lots[0].setup.plan.order[0].board,
    rounds,
  )
  { mode, pins, binding, tasks, original, order, rounds, }
}

///|
fn confirmation_order(
  tasks : Array[@scpi.ConfirmationTask],
  reference : String,
  rounds : Int32,
) -> Array[Json] raise {
  let order = []
  if !tasks.is_empty() {
    let schedule = @scpi.lot_order(reference, tasks.map(t => t.board)[:], 1)
    let mut pos = 0
    for step in schedule {
      let item = Map([
        ("slot", Json(step.slot)),
        ("board", Json(step.board)),
        ("rounds", Json(rounds)),
        ("reference", Json(step.reference)),
      ])
      if !step.reference {
        let task = tasks[pos]
        item["original_slot"] = Json(recovery_slot(task.original_sample))
        item["trigger"] = Json(task.trigger)
        pos += 1
      }
      order.push(Json::object(item))
    }
  }
  order
}

///|
fn ConfirmationPlan::screen(
  self : ConfirmationPlan,
  setup : LotSetup,
  continuation~ : (String, Array[@scpi.ConfirmationTask])? = None,
) -> Json raise {
  let (binding, tasks) = continuation.unwrap_or((self.binding, self.tasks))
  guard setup.raw is Object(src) && !tasks.is_empty() else {
    raise UsageError("no matching positions to confirm")
  }
  Json::object(
    Map([
      ("format", Json("moonscpi-screen-v2")),
      ("confirmation_of", Json(binding)),
      ("reference", src["reference"]),
      ("every", Json(1)),
      ("samples", Json::array(tasks.map(t => Json(t.board)))),
      ("limits", src["limits"]),
    ]),
  )
}

///|
fn ConfirmationPlan::summary(self : ConfirmationPlan) -> Map[String, Json] {
  Map([
    ("format", Json("moonscpi-confirmation-v1")),
    ("mode", Json(self.mode)),
    ("checkpoints", Json::array(self.pins)),
    ("binding", Json(self.binding)),
    ("required", Json(!self.tasks.is_empty())),
    ("positions", Json(self.tasks.length())),
    ("planned_rounds", Json(self.order.length() * self.rounds)),
    ("order", Json::array(self.order)),
  ])
}

///|
async fn lot_confirmation(
  args : ArrayView[String],
  mode : String,
  action : ConfirmationAction,
) -> Int32 {
  let locks = []
  defer close_lots(locks)
  let (lots, rows) = load_lot_history(args, locks, diagnose=true)
  let plan = confirmation_plan(lots, rows, mode)
  let setup = lots[0].setup
  let last = lots[lots.length() - 1]
  match action {
    Preview => {
      line(Json::object(plan.summary()).stringify())
      0
    }
    Start(path, pin, target) => {
      let schedule = plan.screen(setup)
      let ready = pinned_lot_file(path, pin, 8388608)
      let proof = parse_ready(ready)
      for lot in lots {
        lot.setup.baseline.check_replacement(proof)
      }
      let template = pinned_lot_file(
        args[0] + "/template.json",
        setup.template_pin,
        65536,
      )
      create_lot(
        target,
        ready,
        json_bytes(schedule),
        template,
        last.state.last_time,
      )
    }
    Report(target, folder, pin, verify) => {
      let schedule = plan.screen(setup)
      locks.push(lock_workbench(folder, create=false))
      let latest = recovery_lot(folder, pin, source=false, diagnose=true)
      guard latest.setup.raw == schedule &&
        latest.setup.template_pin == setup.template_pin &&
        latest.setup.earliest == last.state.last_time else {
        raise UsageError("confirmation lot does not match source and mode")
      }
      for lot in lots {
        lot.setup.baseline.check_replacement(latest.setup.baseline)
      }
      plan.compare(latest, target, verify)
    }
  }
}

///|
async fn ConfirmationPlan::compare(
  self : ConfirmationPlan,
  latest : RecoveryLot,
  target : String,
  verify : Bool,
) -> Int32 {
  let results = []
  let unresolved = []
  let review = []
  let watch = []
  let csv = StringBuilder()
  csv.write_string(
    "original_slot,board,trigger,confirmation_slot,latest,outcome\n",
  )
  let html = StringBuilder()
  for i, task in self.tasks {
    let new = latest.rows[i]
    guard new.board == task.board && new.sample == task.sample else {
      raise UsageError("confirmation order changed")
    }
    let (detail, finding) = confirmation_reading(
      latest,
      1,
      task.original_sample,
      task.sample,
      task.board,
      new.original,
    )
    let outcome = task.outcome(finding)
    let original = recovery_slot(task.original_sample)
    let slot = recovery_slot(task.sample)
    if outcome == "UNRESOLVED" {
      unresolved.push(Json(original))
    }
    if finding == "REVIEW" {
      review.push(Json(original))
    }
    if finding == "WATCH" {
      watch.push(Json(original))
    }
    let values = [original, task.board, task.trigger, slot, finding, outcome]
    csv.write_string(values.join(",") + "\n")
    html.write_string(
      "<tr><td>" + values.map(xml_escape).join("</td><td>") + "</td></tr>\n",
    )
    results.push(
      Json::object(
        Map([
          ("original_slot", Json(original)),
          ("board", Json(task.board)),
          ("trigger", Json(task.trigger)),
          ("confirmation_slot", Json(slot)),
          ("latest", Json(finding)),
          ("outcome", Json(outcome)),
          ("before", self.original[task.original_sample - 1]),
          ("after", detail),
        ]),
      ),
    )
  }
  let status = if latest.state.stopped {
    1
  } else if !review.is_empty() {
    2
  } else {
    0
  }
  guard latest.state.verdict == Some(status) &&
    latest.state.stopped == !unresolved.is_empty() else {
    raise UsageError("confirmation verdict mismatch")
  }
  let fields = self.summary()
  fields["confirmation"] = latest.incident()
  fields["status"] = Json(status)
  fields["rows"] = Json::array(results)
  fields["unresolved_slots"] = Json::array(unresolved)
  fields["review_slots"] = Json::array(review)
  fields["watch_slots"] = Json::array(watch)
  let result = Json::object(fields)
  let header =
    #|<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    #|<title>MoonSCPI · Confirmation</title><style>body{font:16px/1.5 system-ui;color:#173650;max-width:76rem;margin:2rem auto;padding:0 1rem}h1{border-top:5px solid #167366}div{overflow:auto}table{width:100%;border-collapse:collapse}th,td{padding:.5rem;text-align:left;border-bottom:1px solid #cbd8df}th{background:#edf3f4}code{overflow-wrap:anywhere}tr{break-inside:avoid}@media print{body{font-size:9pt}div{overflow:visible}}</style>
    #|<main><h1>Confirmation ·
  let page = header +
    " " +
    ["PASS", "STOP", "REVIEW"][status] +
    "</h1><p>Mode " +
    self.mode +
    " · " +
    review.length().to_string() +
    " review · " +
    watch.length().to_string() +
    " watch · " +
    unresolved.length().to_string() +
    " unresolved</p><p>Only selected positions are shown. Original findings remain on record.</p><div><table><thead><tr><th>Original</th><th>Board</th><th>Trigger</th><th>New slot</th><th>Latest</th><th>Outcome</th></tr></thead><tbody>" +
    html.to_string() +
    "</tbody></table></div><p>Source binding <code>" +
    self.binding +
    "</code></p><p>Confirmation checkpoint <code>" +
    latest.state.checkpoint +
    "</code></p></main></html>\n"
  write_lot_outputs(
    [
      ("report.json", json_bytes(result)),
      ("outcomes.csv", @utf8.encode(csv.to_string()[:])),
      ("confirmation.html", @utf8.encode(page[:])),
    ],
    target,
    verify,
    "confirmation",
  )
  line(result.stringify())
  status
}
