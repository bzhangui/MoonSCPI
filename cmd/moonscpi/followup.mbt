///|
/// Rebuild from the pinned index and every original ZIP. Never parse an editable CSV.
struct RetestLot {
  raw_plan : Json
  pin : String
  inputs : Array[ScreenInput]
  samples : Array[Json]
  status : Int32
}

///|
async fn retest_lot(root : String, index : String, pin : String) -> RetestLot {
  let (raw_plan, plan, inputs) = replay_screen(root, index, pin)
  guard !plan.windows.is_empty() else {
    raise UsageError("retest requires a v2 screen")
  }
  let (status, result) = plan.sections(
    inputs,
    pin,
    StringBuilder(),
    StringBuilder(),
  )
  guard result is Object(fields) && fields["sections"] is Array(sections) else {
    raise UsageError("invalid screen sections")
  }
  let samples = []
  for section in sections {
    guard section is Object(part) && part["samples"] is Array(rows) else {
      raise UsageError("invalid section samples")
    }
    for row in rows {
      samples.push(row)
    }
  }
  { raw_plan, pin, inputs, samples, status, }
}

///|
fn RetestLot::tasks(self : RetestLot) -> Array[@scpi.RetestTask] raise {
  let boards = []
  let decisions = []
  for sample in self.samples {
    guard sample is Object(fields) &&
      fields["board"] is String(board) &&
      fields["decision"] is String(decision) else {
      raise UsageError("invalid screen decision")
    }
    boards.push(board)
    decisions.push(decision)
  }
  @scpi.retest_queue(boards[:], decisions[:])
}

///|
/// Each distinct board gets one independent reference interval, even for a short lot.
fn RetestLot::next_plan(
  self : RetestLot,
  tasks : Array[@scpi.RetestTask],
) -> Json raise {
  guard self.raw_plan is Object(old) && !tasks.is_empty() else {
    raise UsageError("no retest required")
  }
  Json::object(
    Map([
      ("format", Json("moonscpi-screen-v2")),
      ("reference", old["reference"]),
      ("samples", Json::array(tasks.map(t => Json(t.board)))),
      ("limits", old["limits"]),
      ("every", Json(1)),
      ("retest_of", Json(self.pin)),
    ]),
  )
}

///|
fn retest_cause(t : @scpi.RetestTask) -> Json {
  Json::object(
    Map([
      ("board", Json(t.board)),
      ("held_slots", Json::array(t.held_slots.map(n => Json(n)))),
      ("review_slots", Json::array(t.review_slots.map(n => Json(n)))),
    ]),
  )
}

///|
fn RetestLot::validate_ready(
  self : RetestLot,
  ready : ReadyProof,
) -> Unit raise {
  self.inputs[0].series.baseline.check_replacement(ready)
}

///|
fn ReadyProof::check_replacement(
  original : ReadyProof,
  ready : ReadyProof,
) -> Unit raise {
  ready.require_approval()
  guard original.source == ready.source && original.layout == ready.layout else {
    raise UsageError("retest plan or layout changed")
  }
  for i, now in ready.results {
    let prior = original.results[i]
    guard prior.identity == now.identity &&
      prior.settings.length() == now.settings.length() else {
      raise UsageError("retest instrument or settings changed")
    }
    for j, reading in now.settings {
      prior.check_setting(j, reading)
    }
  }
}

///|
async fn retest_plan(
  root : String,
  index : String,
  pin : String,
  kit : String,
  confirm : (String, String)?,
) -> Int32 {
  let old = retest_lot(root, index, pin)
  let tasks = old.tasks()
  if tasks.is_empty() && confirm is None {
    line(
      Json::object(
        Map([("source_sha256", Json(pin)), ("required", Json(false))]),
      ).stringify(),
    )
    return 0
  }
  let value = old.next_plan(tasks)
  let plan = screen_plan(value)
  let files = Map([])
  let raw = json_bytes(value)
  files["plan.json"] = raw
  let order = []
  for i, board in plan.boards {
    let file = "rules-" + plan.slot(i) + ".json"
    let bytes = json_bytes(old.inputs[0].series.policy.rules_for(board))
    files[file] = bytes
    order.push(
      Json::object(
        Map([
          ("slot", Json(plan.slot(i))),
          ("board", Json(board)),
          ("rules", Json(file)),
          ("sha256", Json(sha256(bytes[:]))),
        ]),
      ),
    )
  }
  let manifest = Json::object(
    Map([
      ("format", Json("moonscpi-retest-kit-v1")),
      ("source_sha256", Json(pin)),
      ("required", Json(true)),
      ("plan_sha256", Json(sha256(raw[:]))),
      ("causes", Json::array(tasks.map(retest_cause))),
      ("order", Json::array(order)),
    ]),
  )
  files["order.json"] = json_bytes(manifest)
  if confirm is Some((file, approved)) {
    old.validate_ready(load_ready(file, approved))
    for name, content in files {
      guard read_bytes(kit + "/" + name, 131072) == content else {
        raise UsageError("changed retest kit: " + name)
      }
    }
    line(
      Json::object(
        Map([
          ("checked", Json(true)),
          ("ready_sha256", Json(approved)),
          ("kit", manifest),
        ]),
      ).stringify(),
    )
  } else {
    let dir = new_output_directory(kit)
    defer dir.close()
    for name, content in files {
      write_file_atomically(kit + "/" + name, content)
    }
    line(manifest.stringify())
  }
  0
}

///|
fn session_time(item : Json) -> Double raise UsageError {
  guard item is Object(f) && f["started_unix_ms"] is Number(t, repr=_) else {
    raise UsageError("missing session time")
  }
  t
}

///|
fn RetestLot::check_repeat(
  self : RetestLot,
  next : RetestLot,
  tasks : Array[@scpi.RetestTask],
) -> Unit raise {
  guard self.next_plan(tasks) == next.raw_plan &&
    tasks.length() == next.samples.length() else {
    raise UsageError("retest plan does not match the source findings")
  }
  self.validate_ready(next.inputs[0].series.baseline)
  guard self.inputs[0].series.policy.same_conditions(
    next.inputs[0].series.policy,
  ) else {
    raise UsageError("retest acquisition rules changed")
  }
  let last = self.inputs[self.inputs.length() - 1].series.sessions
  guard session_time(next.inputs[0].series.sessions[0]) >
    session_time(last[last.length() - 1]) else {
    raise UsageError("retest must start after the source sessions")
  }
  guard !next.inputs.any(row => {
    self.inputs.any(prior => prior.digest == row.digest)
  }) else {
    raise UsageError("source series reused as retest")
  }
}

///|
async fn retest_compare(
  root : String,
  index : String,
  pin : String,
  folder : String,
  file : String,
  digest : String,
  target : String,
  verify : Bool,
) -> Int32 {
  let old = retest_lot(root, index, pin)
  let tasks = old.tasks()
  let next = retest_lot(folder, file, digest)
  old.check_repeat(next, tasks)
  let results = []
  let pending = []
  let csv = StringBuilder()
  csv.write_string(
    "board,held_slots,review_slots,retest_slot,decision,outcome\n",
  )
  for i, task in tasks {
    let sample = next.samples[i]
    guard sample is Object(f) &&
      f["board"] == Json(task.board) &&
      f["decision"] is String(decision) &&
      f["slot"] is String(slot) else {
      raise UsageError("mismatched retest sample")
    }
    let outcome = task.outcome(decision)
    if decision != "PASS" {
      pending.push(Json(task.board))
    }
    let history = old.samples.filter(row => {
      row is Object(fields) && fields.get("board") == Some(Json(task.board))
    })
    results.push(
      Json::object(
        Map([
          ("cause", retest_cause(task)),
          ("history", Json::array(history)),
          ("retest", sample),
          ("outcome", Json(outcome)),
        ]),
      ),
    )
    csv.write_string(
      [
        task.board,
        task.held_slots.map(n => n.to_string()).join("|"),
        task.review_slots.map(n => n.to_string()).join("|"),
        slot,
        decision,
        outcome,
      ].join(",") +
      "\n",
    )
  }
  let report = Json::object(
    Map([
      ("format", Json("moonscpi-retest-v1")),
      ("source_sha256", Json(pin)),
      ("retest_sha256", Json(digest)),
      ("source_status", Json(old.status)),
      ("status", Json(next.status)),
      ("pending", Json::array(pending)),
      ("results", Json::array(results)),
    ]),
  )
  let raw = json_bytes(report)
  let table = @utf8.encode(csv.to_string()[:])
  if verify {
    guard read_bytes(target + "/report.json", 16777216) == raw &&
      read_bytes(target + "/outcomes.csv", 16777216) == table else {
      raise UsageError("retest comparison mismatch")
    }
  } else {
    let dir = new_output_directory(target)
    defer dir.close()
    write_file_atomically(target + "/outcomes.csv", table)
    write_file_atomically(target + "/report.json", raw)
  }
  line(report.stringify())
  next.status
}
