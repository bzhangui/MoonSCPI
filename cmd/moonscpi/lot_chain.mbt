///|
/// Acquire in source order and hold every lock until the last output is committed.
/// A new chain is always replayed from raw lot evidence, never from an edited report.
fn close_lots(locks : Array[@fs.File]) -> Unit {
  for file in locks {
    file.close()
  }
}

///|
async fn load_lot_history(
  args : ArrayView[String],
  locks : Array[@fs.File],
  diagnose~ : Bool,
) -> (Array[RecoveryLot], Array[@scpi.RecoveryHistory]) {
  guard args.length() >= 2 && args.length() <= 18 && args.length() % 2 == 0 else {
    raise UsageError(
      "provide original DIR PIN followed by up to eight recovery DIR PIN pairs",
    )
  }
  let lots : Array[RecoveryLot] = []
  for i in 0..<(args.length() / 2) {
    let root = args[i * 2]
    let pin = args[i * 2 + 1]
    guard !lots.iter().any(l => l.state.checkpoint == pin) else {
      raise UsageError("duplicate lot checkpoint")
    }
    if i > 0 && !lots[i - 1].state.stopped {
      raise UsageError("cannot extend a completed lot")
    }
    locks.push(lock_workbench(root, create=false))
    let lot = recovery_lot(root, pin, source=i == 0, diagnose~)
    if i > 0 {
      lots[i - 1].validate(lot)
      // Numeric tolerances must not accumulate through successive rechecks.
      lots[0].setup.baseline.check_replacement(lot.setup.baseline)
    }
    lots.push(lot)
  }
  let rows = @scpi.recovery_history(lots.map(l => l.rows)[:])
  let last = lots[lots.length() - 1]
  guard last.state.stopped == rows.iter().any(r => r.next_sample is Some(_)) else {
    raise UsageError("inconsistent lot stop and outstanding positions")
  }
  (lots, rows)
}

///|
async fn lot_chain(
  args : ArrayView[String],
  target : String,
  verify~ : Bool = false,
  diagnose~ : Bool = false,
  precheck~ : (String, String)? = None,
) -> Int32 {
  let locks = []
  defer close_lots(locks)
  let (lots, rows) = load_lot_history(args, locks, diagnose~)
  let last = lots[lots.length() - 1]
  if precheck is Some((ready, approved)) {
    guard last.state.stopped else {
      raise UsageError("cannot extend a completed lot")
    }
    guard lots.length() < 9 else {
      raise UsageError("eight recoveries reached")
    }
    let raw = pinned_lot_file(ready, approved, 8388608)
    let baseline = parse_ready(raw)
    lots[0].setup.baseline.check_replacement(baseline)
    last.setup.baseline.check_replacement(baseline)
    let rules = pinned_lot_file(
      args[0] + "/template.json",
      last.setup.template_pin,
      65536,
    )
    return create_lot(
      target,
      raw,
      json_bytes(last.plan()),
      rules,
      last.state.last_time,
    )
  }
  if diagnose {
    diagnosis_report(lots, rows, target, verify)
  } else {
    chain_report(lots, rows, target, verify)
  }
}

///|
async fn chain_report(
  lots : Array[RecoveryLot],
  rows : Array[@scpi.RecoveryHistory],
  target : String,
  verify : Bool,
) -> Int32 {
  let last = lots[lots.length() - 1]
  let stopped = last.state.stopped
  let status = if stopped {
    1
  } else if rows.iter().any(r => r.decision == "REVIEW") {
    2
  } else {
    0
  }
  let action = if stopped {
    if lots.length() == 9 {
      "LIMIT"
    } else {
      "RECHECK_BENCH"
    }
  } else if status == 2 {
    "REVIEW"
  } else {
    "PASS"
  }
  let csv = StringBuilder()
  csv.write_string("original_slot,board,decision,last_lot,history,next_slot\n")
  let sheet = StringBuilder()
  sheet.write_string("slot,board,original_slot,rounds\n")
  let pending = []
  let records = []
  let positions = []
  let table = StringBuilder()
  let mut count = 0
  for i, row in rows {
    let slot = recovery_slot(i + 1)
    if row.decision != "PASS" {
      pending.push(Json(slot))
    }
    let next = if action == "RECHECK_BENCH" {
      row.next_sample.map(recovery_slot)
    } else {
      None
    }
    if next is Some(_) {
      positions.push(i)
    }
    let log = []
    let path = []
    for j, value in row.observations {
      let slot_name = recovery_slot(row.slots[j])
      log.push(
        Json::object(
          Map([
            ("lot", Json(j + 1)),
            ("slot", Json(slot_name)),
            ("finding", Json(value)),
          ]),
        ),
      )
      path.push((j + 1).to_string() + ":" + slot_name + " " + value)
    }
    let route = path.join(" / ")
    let dest = next.unwrap_or("")
    let n = row.observations.length()
    if row.decision == "PASS" {
      count += 1
    }
    csv.write_string(
      [slot, row.board, row.decision, n.to_string(), route, dest].join(",") +
      "\n",
    )
    records.push(
      Json::object(
        Map([
          ("original_slot", Json(slot)),
          ("board", Json(row.board)),
          ("decision", Json(row.decision)),
          ("history", Json::array(log)),
          ("next_slot", next.map(s => Json(s)).unwrap_or(Json::null())),
        ]),
      ),
    )
    table.write_string(
      "<tr><th>" +
      slot +
      "</th><td>" +
      xml_escape(row.board) +
      "</td><td class=\"" +
      row.decision +
      "\">" +
      row.decision +
      "</td><td>" +
      xml_escape(route) +
      "</td><td>" +
      dest +
      "</td></tr>\n",
    )
  }
  let rounds = last.setup.policy.rounds
  let queue = []
  if !positions.is_empty() {
    let order = @scpi.lot_order(
      last.setup.plan.order[0].board,
      positions.map(i => rows[i].board)[:],
      1,
    )
    let mut pos = 0
    for item in order {
      let original = if item.reference {
        ""
      } else {
        let value = recovery_slot(positions[pos] + 1)
        pos += 1
        value
      }
      sheet.write_string(
        [item.slot, item.board, original, rounds.to_string()].join(",") + "\n",
      )
      queue.push(
        Json::object(
          Map([
            ("slot", Json(item.slot)),
            ("board", Json(item.board)),
            (
              "original_slot",
              if item.reference {
                Json::null()
              } else {
                Json(original)
              },
            ),
          ]),
        ),
      )
    }
  }
  let planned = queue.length() * rounds
  let mut total = 0
  let timeline = StringBuilder()
  for lot in lots {
    guard lot.state.summary is Object(f) &&
      f["archived_rounds"] is Number(n, repr=_) &&
      f["reason"] is String(reason) else {
      raise UsageError("invalid lot summary")
    }
    total += n.to_int()
    let result = if lot.state.stopped {
      reason + " at " + lot.stopped_at.unwrap_or("")
    } else {
      "FINISH"
    }
    timeline.write_string(
      "<li>" +
      xml_escape(result) +
      " · " +
      n.to_int().to_string() +
      " rounds <code>" +
      lot.state.checkpoint +
      "</code></li>\n",
    )
  }
  let report = Json::object(
    Map([
      ("format", Json("moonscpi-lot-chain-v1")),
      ("status", Json(status)),
      ("action", Json(action)),
      ("passed", Json(count)),
      ("archived_rounds", Json(total)),
      ("pending_slots", Json::array(pending)),
      ("next_rounds", Json(planned)),
      ("rounds_per_slot", Json(rounds)),
      ("next_order", Json::array(queue)),
      ("lots", Json::array(lots.map(l => l.context()))),
      ("rows", Json::array(records)),
    ]),
  )
  let head =
    #|<!doctype html>
    #|<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    #|<title>MoonSCPI · Lot handover</title>
    #|<style>
    #|body{font:16px/1.5 system-ui;color:#132e40;max-width:72rem;margin:2rem auto;padding:0 1rem}
    #|h1{border-top:5px solid #147668;padding-top:.5rem}table{width:100%;border-collapse:collapse}
    #|td,th{border-bottom:1px solid #ccd6dd;text-align:left;padding:.45rem}th{background:#eef3f6}
    #|.PASS{color:#006456}.HOLD{color:#a02e1a}.REVIEW{color:#874d02}code{display:block;overflow-wrap:anywhere}
    #|div{overflow:auto}tr,li{break-inside:avoid}@media print{body{font-size:10pt;margin:0}div{overflow:visible}}
    #|</style><main><h1>Lot handover ·
  let html = head +
    " " +
    action +
    "</h1><p>" +
    count.to_string() +
    " / " +
    rows.length().to_string() +
    " passed · " +
    total.to_string() +
    " archived rounds · " +
    planned.to_string() +
    " rounds scheduled</p>" +
    "<div><table><thead><tr><th>Original</th><th>Board</th><th>Decision</th><th>Lot, slot and finding</th><th>Next slot</th></tr></thead><tbody>" +
    table.to_string() +
    "</tbody></table></div><h2>Lot checkpoints</h2><ol>" +
    timeline.to_string() +
    "</ol><p>Keep checkpoints independently. Only RECHECK_BENCH allows another recovery. Confirm references and boards against next.csv after a new bench check.</p></main></html>\n"
  let outputs = [
    ("positions.csv", @utf8.encode(csv.to_string()[:])),
    ("next.csv", @utf8.encode(sheet.to_string()[:])),
    ("handover.html", @utf8.encode(html[:])),
    ("report.json", json_bytes(report)),
  ]
  write_lot_outputs(outputs, target, verify, "lot chain")
  line(report.stringify())
  status
}

///|
async fn write_lot_outputs(
  outputs : Array[(String, Bytes)],
  target : String,
  verify : Bool,
  label : String,
) -> Unit {
  for item in outputs {
    guard item.1.length() <= 16777216 else {
      raise UsageError(label + " output too large")
    }
  }
  if verify {
    for item in outputs {
      guard read_bytes(target + "/" + item.0, 16777216) == item.1 else {
        raise UsageError(label + " output mismatch: " + item.0)
      }
    }
  } else {
    let dir = new_output_directory(target)
    defer dir.close()
    for item in outputs {
      write_file_atomically(target + "/" + item.0, item.1)
    }
  }
}
