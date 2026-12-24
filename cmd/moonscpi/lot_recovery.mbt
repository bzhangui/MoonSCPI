///|
/// Classify each scheduled occurrence, including work never reached after STOP.
/// Only sections whose closing reference was committed can yield PASS or REVIEW.
struct RecoveryLot {
  setup : LotSetup
  state : LotState
  rows : Array[@scpi.RecoveryRow]
  stopped_at : String?
}

///|
async fn recovery_lot(
  root : String,
  pin : String,
  source~ : Bool,
  diagnose~ : Bool = false,
) -> RecoveryLot {
  let setup = read_lot(root)
  let state = inspect_lot(root, setup, diagnose~)
  state.expect(pin)
  guard state.verdict is Some(_) else {
    raise UsageError("unfinished lot: continue with lot-step")
  }
  if source {
    guard diagnose || state.stopped else {
      raise UsageError("lot recovery requires STOP")
    }
    guard setup.raw is Object(plan) && !plan.contains("recovery_of") else {
      raise UsageError("retry recovery from the original stopped lot")
    }
  }
  let decisions = Map([])
  for section in state.sections {
    guard section is Object(f) && f["samples"] is Array(items) else {
      raise UsageError("invalid lot section")
    }
    for item in items {
      guard item is Object(row) else { raise UsageError("invalid lot sample") }
      decisions[job_text(row, "slot", "sample")] = job_text(
        row, "decision", "sample",
      )
    }
  }
  let boards = []
  let findings = []
  let n = state.pins.length()
  let failure = state.cursor is Some(_)
  for i, item in setup.plan.order {
    if item.reference {
      continue
    }
    let finding = match decisions.get(item.slot) {
      Some(value) => value
      None if i < n => "PENDING"
      None if failure && i == n => "FAILED"
      None => "UNTESTED"
    }
    boards.push(item.board)
    findings.push(finding)
  }
  let stopped_at = if !state.stopped {
    None
  } else if failure {
    Some(setup.plan.slot(n))
  } else {
    Some(setup.plan.slot(n - 1))
  }
  let rows = @scpi.recovery_queue(boards[:], findings[:])
  { setup, state, rows, stopped_at, }
}

///|
/// Use one reference interval per recovered sample. The original checkpoint
/// binds the complete prefix and any failed tail, even before the first sample.
fn RecoveryLot::plan(self : RecoveryLot) -> Json raise {
  let queue = self.rows.filter(row => row.recovery_sample is Some(_))
  guard !queue.is_empty() && self.setup.raw is Object(original) else {
    raise UsageError("no positions to recover")
  }
  Json::object(
    Map([
      ("format", Json("moonscpi-screen-v2")),
      ("reference", original["reference"]),
      ("samples", Json::array(queue.map(row => Json(row.board)))),
      ("every", Json(1)),
      ("limits", original["limits"]),
      ("recovery_of", Json(self.state.checkpoint)),
    ]),
  )
}

///|
async fn lot_recover(
  root : String,
  pin : String,
  ready : String,
  approved : String,
  target : String,
) -> Int32 {
  let lock = lock_workbench(root, create=false)
  defer lock.close()
  let old = recovery_lot(root, pin, source=true)
  let raw = pinned_lot_file(ready, approved, 8388608)
  old.setup.baseline.check_replacement(parse_ready(raw))
  let template = pinned_lot_file(
    root + "/template.json",
    old.setup.template_pin,
    65536,
  )
  create_lot(target, raw, json_bytes(old.plan()), template, old.state.last_time)
}

///|
fn RecoveryLot::validate(self : RecoveryLot, other : RecoveryLot) -> Unit raise {
  guard other.setup.raw == self.plan() &&
    other.setup.earliest == self.state.last_time &&
    other.setup.template_pin == self.setup.template_pin else {
    raise UsageError("recovery lot does not match stopped source")
  }
  self.setup.baseline.check_replacement(other.setup.baseline)
}

///|
fn RecoveryLot::context(self : RecoveryLot) -> Json {
  Json::object(
    Map([
      ("progress", self.state.summary),
      ("stopped_at", self.stopped_at.map(s => Json(s)).unwrap_or(Json::null())),
      ("sections", Json::array(self.state.sections)),
    ]),
  )
}

///|
fn recovery_slot(number : Int32) -> String {
  "sample-" + number.to_string()
}

///|
/// Report each original position, not just the last decision for each barcode.
/// All CSV text comes from validated board identifiers or fixed labels.
fn RecoveryLot::result(
  self : RecoveryLot,
  next : RecoveryLot?,
) -> (Json, Bytes, Int32) raise {
  let csv = StringBuilder()
  csv.write_string(
    "original_slot,board,original,action,recovery_slot,latest,decision\n",
  )
  let records = []
  let pending = []
  let mut kept = 0
  let mut status = match next {
    Some(other) if !other.state.stopped => 0
    _ => 1
  }
  for row in self.rows {
    let original = recovery_slot(row.sample)
    let latest = match (row.recovery_sample, next) {
      (Some(index), Some(other)) => {
        guard other.rows.get(index - 1) is Some(replacement) &&
          replacement.board == row.board else {
          raise UsageError("recovery board or position mismatch")
        }
        Some(replacement.original)
      }
      _ => None
    }
    let action = match row.original {
      "PASS" => {
        kept += 1
        "KEEP"
      }
      "UNTESTED" => "COLLECT"
      _ => "RECHECK"
    }
    let target = row.recovery_sample.map(recovery_slot)
    let decision = if next is None { row.original } else { row.resolve(latest) }
    if decision != "PASS" {
      pending.push(Json(original))
    }
    if next is Some(_) {
      if decision == "HOLD" {
        status = 1
      } else if decision == "REVIEW" && status == 0 {
        status = 2
      }
    }
    records.push(
      Json::object(
        Map([
          ("original_slot", Json(original)),
          ("board", Json(row.board)),
          ("original", Json(row.original)),
          ("action", Json(action)),
          ("recovery_slot", target.map(s => Json(s)).unwrap_or(Json::null())),
          ("latest", latest.map(s => Json(s)).unwrap_or(Json::null())),
          ("decision", Json(decision)),
        ]),
      ),
    )
    csv.write_string(
      [
        original,
        row.board,
        row.original,
        action,
        target.unwrap_or(""),
        latest.unwrap_or(""),
        decision,
      ].join(",") +
      "\n",
    )
  }
  let count = self.rows.length() - kept
  let report = Json::object(
    Map([
      (
        "format",
        Json(
          if next is None {
            "moonscpi-lot-triage-v1"
          } else {
            "moonscpi-lot-merge-v1"
          },
        ),
      ),
      ("source", self.context()),
      ("recovery", next.map(r => r.context()).unwrap_or(Json::null())),
      ("status", Json(status)),
      ("kept_samples", Json(kept)),
      ("recovery_samples", Json(count)),
      ("recovery_rounds", Json((2 * count + 1) * self.setup.policy.rounds)),
      ("pending_slots", Json::array(pending)),
      ("rows", Json::array(records)),
    ]),
  )
  (report, @utf8.encode(csv.to_string()[:]), status)
}

///|
async fn RecoveryLot::export_result(
  self : RecoveryLot,
  next : RecoveryLot?,
  target : String,
  verify : Bool,
) -> Int32 {
  let (report, csv, status) = self.result(next)
  let raw = json_bytes(report)
  let path = target + "/report.json"
  let table = target + "/positions.csv"
  guard raw.length() <= 16777216 else {
    raise UsageError("recovery report too large")
  }
  if verify {
    guard read_bytes(path, 16777216) == raw && read_bytes(table, 65536) == csv else {
      raise UsageError("recomputed recovery output mismatch")
    }
  } else {
    let dir = new_output_directory(target)
    defer dir.close()
    write_file_atomically(table, csv)
    write_file_atomically(path, raw)
  }
  line(report.stringify())
  // Triage success means a verified stop list, never a passing measurement.
  if next is None {
    0
  } else {
    status
  }
}

///|
async fn lot_triage(
  root : String,
  pin : String,
  target : String,
  verify : Bool,
) -> Int32 {
  let lock = lock_workbench(root, create=false)
  defer lock.close()
  let old = recovery_lot(root, pin, source=true)
  old.export_result(None, target, verify)
}

///|
async fn lot_merge(
  root : String,
  pin : String,
  folder : String,
  token : String,
  target : String,
  verify : Bool,
) -> Int32 {
  let lock = lock_workbench(root, create=false)
  defer lock.close()
  let old = recovery_lot(root, pin, source=true)
  let second = lock_workbench(folder, create=false)
  defer second.close()
  let next = recovery_lot(folder, token, source=false)
  old.validate(next)
  old.export_result(Some(next), target, verify)
}
