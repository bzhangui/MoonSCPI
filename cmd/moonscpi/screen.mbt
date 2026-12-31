///|
/// Slot names are generated here. A plan never supplies filesystem paths.
struct ScreenPlan {
  order : Array[@scpi.LotSlot]
  boards : Array[String]
  slots : Array[String]
  windows : Array[@scpi.ScreenWindow]
  limits : Map[String, @scpi.ScreenLimits]
}

///|
fn screen_plan(value : Json) -> ScreenPlan raise {
  let segmented = value is Object(root) &&
    root.get("format") == Some(Json("moonscpi-screen-v2"))
  let fields = ["format", "reference", "samples", "limits"]
  if segmented {
    fields.push("every")
    if value is Object(items) && items.contains("retest_of") {
      guard items["retest_of"] is String(parent) && valid_sha256(parent) else {
        raise UsageError("invalid retest source digest")
      }
      fields.push("retest_of")
    } else if value is Object(items) && items.contains("recovery_of") {
      guard items["recovery_of"] is String(parent) && valid_sha256(parent) else {
        raise UsageError("invalid recovery source digest")
      }
      fields.push("recovery_of")
    } else if value is Object(items) && items.contains("confirmation_of") {
      guard items["confirmation_of"] is String(parent) && valid_sha256(parent) else {
        raise UsageError("invalid confirmation digest")
      }
      fields.push("confirmation_of")
    }
  }
  let f = job_fields(value, fields, "screen plan")
  guard (segmented || f["format"] == Json("moonscpi-screen-v1")) &&
    f["samples"] is Array(samples) &&
    samples.length() > 0 &&
    samples.length() <= 32 &&
    f["limits"] is Object(rows) &&
    !rows.is_empty() else {
    raise UsageError("invalid screen plan or sample count")
  }
  let reference = job_text(f, "reference", "screen")
  let boards = [reference]
  for item in samples {
    guard item is String(id) && id != reference else {
      raise UsageError("sample must differ from reference")
    }
    boards.push(id)
  }
  boards.push(reference)
  for id in boards + rows.keys().to_array() {
    guard id.length() <= 64 &&
      id
      .iter()
      .all(x => {
        (x >= 'a' && x <= 'z') ||
        (x >= 'A' && x <= 'Z') ||
        (x >= '0' && x <= '9') ||
        x == '-' ||
        x == '_'
      }) &&
      id.iter().next() is Some(c) &&
      (
        (c >= 'a' && c <= 'z') ||
        (c >= 'A' && c <= 'Z') ||
        (c >= '0' && c <= '9')
      ) else {
      raise UsageError("invalid screen board or metric identifier")
    }
  }
  let limits = Map([])
  for name, row in rows {
    limits[name] = @scpi.ScreenLimits::parse(row)
  }
  let every = if segmented {
    guard f["every"] is Number(n, repr=_) &&
      n >= 1 &&
      n <= 32 &&
      n.to_int().to_double() == n else {
      raise UsageError("invalid screen cadence")
    }
    n.to_int()
  } else {
    samples.length()
  }
  let schedule = @scpi.screen_windows(samples.length(), every)
  let order = @scpi.lot_order(reference, boards[1:boards.length() - 1], every)
  {
    order,
    boards: order.map(x => x.board),
    slots: order.map(x => x.slot),
    limits,
    windows: if segmented {
      schedule
    } else {
      []
    },
  }
}

///|
fn ScreenPlan::slot(self : ScreenPlan, i : Int32) -> String {
  self.slots[i]
}

///|
fn ScreenPlan::index_format(self : ScreenPlan) -> String {
  if self.windows.is_empty() {
    "moonscpi-screen-index-v1"
  } else {
    "moonscpi-screen-index-v2"
  }
}

///|
/// Index local report digests for operator approval. Full replay happens on every decision.
async fn screen_index(root : String, file : String, target : String) -> Int32 {
  let value = @json.parse(
    read_text(file, 65536)[:],
    reject_duplicate_keys=true,
    preserve_number_repr=true,
  )
  let plan = screen_plan(value)
  plan.check_slots(root)
  let pins = Map([])
  for i, board in plan.boards {
    let slot = plan.slot(i)
    let bytes = read_bytes(root + "/" + slot + "/report.json", 16777216)
    guard @json.parse(
        @utf8.decode(bytes[:])[:],
        reject_duplicate_keys=true,
        preserve_number_repr=true,
      )
      is Object(report) &&
      report.get("board") == Some(Json(board)) else {
      raise UsageError("wrong board in " + slot)
    }
    let digest = sha256(bytes[:])
    if pins.values().any(v => v == Json(digest)) {
      raise UsageError("reused series report in " + slot)
    }
    pins[slot] = Json(digest)
  }
  let index = Json::object(
    Map([
      ("format", Json(plan.index_format())),
      ("plan", value),
      ("reports", Json::object(pins)),
    ]),
  )
  let bytes = json_bytes(index)
  guard bytes.length() <= 131072 else {
    raise UsageError("screen index too large")
  }
  write_file_atomically(target, bytes)
  line(
    Json::object(Map([("sha256", Json(sha256(bytes[:]))), ("index", index)])).stringify(),
  )
  0
}

///|
struct ScreenInput {
  series : SeriesRun
  status : Int32
  digest : String
}

///|
async fn ScreenPlan::replay(
  self : ScreenPlan,
  root : String,
  pins : Map[String, Json],
  partial~ : Bool = false,
) -> Array[ScreenInput] {
  guard partial || pins.length() == self.boards.length() else {
    raise UsageError("screen report count mismatch")
  }
  let inputs : Array[ScreenInput] = []
  let mut last = 0.0
  for i, board in self.boards {
    let slot = self.slot(i)
    if partial && i == pins.length() {
      break
    }
    let digest = job_text(pins, slot, "screen reports")
    guard !inputs.any(input => input.digest == digest) else {
      raise UsageError("reused series report in " + slot)
    }
    let (series, status, _) = verified_series(root + "/" + slot, digest)
    guard series.policy.board == board &&
      !series.blocked &&
      !series.sessions.is_empty() else {
      raise UsageError("wrong board, blocked or missing sessions in " + slot)
    }
    guard series.values.length() == self.limits.length() &&
      self.limits.keys().all(k => series.values.contains(k)) else {
      raise UsageError("screen metrics mismatch")
    }
    if i > 0 {
      let first = inputs[0].series
      guard series.baseline.digest == first.baseline.digest &&
        series.policy.same_conditions(first.policy) else {
        raise UsageError("changed readiness or series conditions in " + slot)
      }
    }
    for j, session in series.sessions {
      guard session is Object(f) &&
        f["started_unix_ms"] is Number(ms, repr=_) &&
        ms >= last &&
        (j > 0 || ms > last) else {
        raise UsageError("out of order sessions in " + slot)
      }
      last = ms
    }
    inputs.push({ series, status, digest, })
  }
  inputs
}

///|
fn ScreenPlan::evaluate(
  self : ScreenPlan,
  inputs : ArrayView[ScreenInput],
  pin : String,
  csv : StringBuilder,
  counts : Map[String, Int32],
  start~ : Int32 = 0,
  block~ : Bool = false,
) -> (Int32, Json) raise {
  let a = inputs[0]
  let b = inputs[inputs.length() - 1]
  let refs = Map([])
  let checks = []
  let mut hold = block || a.status != 0 || b.status != 0
  for name, rule in self.limits {
    let r = rule.reference(a.series.values[name][:], b.series.values[name][:])
    refs[name] = r
    hold = hold || r.before_outside || r.after_outside || r.shifted
    checks.push(
      Json::object(
        Map([
          ("metric", Json(name)),
          ("before_mv", Json(r.before_mv)),
          ("after_mv", Json(r.after_mv)),
          ("center_mv", Json(r.center_mv)),
          ("shift_mv", Json(r.shift_mv)),
          ("noise_mv", Json(r.noise_mv)),
          ("before_outside", Json(r.before_outside)),
          ("after_outside", Json(r.after_outside)),
          ("shifted", Json(r.shifted)),
        ]),
      ),
    )
  }
  let rows = []
  let mut status = if hold { 1 } else { 0 }
  let flagged = []
  if start == 0 {
    csv.write_string(
      "slot,board,attempt,series_status,decision,metric,mean_mv,mean_delta_mv,peak_delta_mv,peak_round,noise_increase_mv,failed\n",
    )
  }
  for i in 1..<(inputs.length() - 1) {
    let item = inputs[i]
    let board = item.series.policy.board
    let attempt = counts.get(board).unwrap_or(0) + 1
    counts[board] = attempt
    let details = []
    let lines = []
    let mut failed = item.status != 0
    if !hold {
      for name, r in refs {
        let x = r.compare(item.series.values[name][:])
        failed = failed || !x.failed.is_empty()
        details.push(
          Json::object(
            Map([
              ("metric", Json(name)),
              ("mean_mv", Json(x.mean_mv)),
              ("mean_delta_mv", Json(x.mean_delta_mv)),
              ("peak_delta_mv", Json(x.peak_delta_mv)),
              ("peak_round", Json(x.peak_round)),
              ("noise_increase_mv", Json(x.noise_increase_mv)),
              ("failed", Json::array(x.failed.map(s => Json(s)))),
            ]),
          ),
        )
        lines.push(
          [
            name,
            x.mean_mv.to_string(),
            x.mean_delta_mv.to_string(),
            x.peak_delta_mv.to_string(),
            x.peak_round.to_string(),
            x.noise_increase_mv.to_string(),
            x.failed.join("|"),
          ].join(","),
        )
      }
    } else {
      lines.push(",,,,,,")
    }
    let decision = if hold {
      "HOLD"
    } else if failed {
      status = 2
      if !flagged.contains(board) {
        flagged.push(board)
      }
      "REVIEW"
    } else {
      "PASS"
    }
    for row in lines {
      csv.write_string(
        [
          self.slot(start + i),
          board,
          attempt.to_string(),
          item.status.to_string(),
          decision,
          row,
        ].join(",") +
        "\n",
      )
    }
    rows.push(
      Json::object(
        Map([
          ("slot", Json(self.slot(start + i))),
          ("board", Json(board)),
          ("attempt", Json(attempt)),
          ("series_status", Json(item.status)),
          ("failed_rounds", Json::array(item.series.failures)),
          ("decision", Json(decision)),
          ("metrics", Json::array(details)),
        ]),
      ),
    )
  }
  let report = Json::object(
    Map([
      ("format", Json("moonscpi-screen-report-v1")),
      ("index_sha256", Json(pin)),
      ("status", Json(status)),
      ("reference", Json(self.boards[0])),
      ("before_status", Json(a.status)),
      ("after_status", Json(b.status)),
      ("checks", Json::array(checks)),
      ("samples", Json::array(rows)),
      ("distinct_boards", Json(counts.length())),
      ("review_boards", Json::array(flagged.map(s => Json(s)))),
    ]),
  )
  (status, report)
}

///|
async fn replay_screen(
  root : String,
  index : String,
  pin : String,
) -> (Json, ScreenPlan, Array[ScreenInput]) {
  let bytes = read_bytes(index, 131072)
  guard sha256(bytes[:]) == pin else {
    raise UsageError("screen index SHA-256 mismatch")
  }
  let f = job_fields(
    @json.parse(
      @utf8.decode(bytes[:])[:],
      reject_duplicate_keys=true,
      preserve_number_repr=true,
    ),
    ["format", "plan", "reports"],
    "screen index",
  )
  let plan = screen_plan(f["plan"])
  guard f["format"] == Json(plan.index_format()) && f["reports"] is Object(pins) else {
    raise UsageError("invalid screen index")
  }
  plan.check_slots(root)
  (f["plan"], plan, plan.replay(root, pins))
}

///|
async fn screen_run(
  root : String,
  index : String,
  pin : String,
  target : String,
  verify : Bool,
) -> Int32 {
  let (_, plan, inputs) = replay_screen(root, index, pin)
  let samples = StringBuilder()
  let retest = StringBuilder()
  let segmented = !plan.windows.is_empty()
  let (status, report) = if segmented {
    plan.sections(inputs, pin, samples, retest)
  } else {
    plan.evaluate(inputs[:], pin, samples, Map([]))
  }
  let csv = @utf8.encode(samples.to_string()[:])
  let todo = @utf8.encode(retest.to_string()[:])
  let raw = json_bytes(report)
  if verify {
    guard read_bytes(target + "/report.json", 16777216) == raw &&
      read_bytes(target + "/samples.csv", 16777216) == csv &&
      (!segmented || read_bytes(target + "/retest.csv", 16777216) == todo) else {
      raise UsageError("recomputed screen output mismatch")
    }
  } else {
    let dir = new_output_directory(target)
    defer dir.close()
    write_file_atomically(target + "/samples.csv", csv)
    if segmented {
      write_file_atomically(target + "/retest.csv", todo)
    }
    write_file_atomically(target + "/report.json", raw)
  }
  line(report.stringify())
  status
}
