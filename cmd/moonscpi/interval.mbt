///|
/// Both guided collection and the final report use the same section verdicts.
fn ScreenPlan::sections(
  self : ScreenPlan,
  inputs : Array[ScreenInput],
  pin : String,
  samples : StringBuilder,
  retest : StringBuilder,
) -> (Int32, Json) raise {
  let sections = []
  let counts = Map([])
  let mut status = 0
  let held : Array[String] = []
  let review : Array[String] = []
  let todo : Array[String] = []
  retest.write_string(
    "section,slot,board,attempt,decision,action,series_status\n",
  )
  for index, w in self.windows {
    if w.closing >= inputs.length() {
      break
    }
    let anchor = inputs[0]
    let left = inputs[w.opening]
    let right = inputs[w.closing]
    let mut block = anchor.status != 0
    let shifts = []
    for name, rule in self.limits {
      let result = rule.interval(
        anchor.series.values[name][:],
        left.series.values[name][:],
        right.series.values[name][:],
      )
      block = block || result.hold
      shifts.push(
        Json::object(
          Map([
            ("metric", Json(name)),
            ("opening_delta_mv", Json(result.opening_delta_mv)),
            ("closing_delta_mv", Json(result.closing_delta_mv)),
            ("anchor_failed", Json(result.anchor_failed)),
          ]),
        ),
      )
    }
    let (code, summary) = self.evaluate(
      inputs[w.opening:w.closing + 1],
      pin,
      samples,
      counts,
      start=w.opening,
      block~,
    )
    if code == 1 || (status == 0 && code == 2) {
      status = code
    }
    guard summary is Object(detail) && detail["samples"] is Array(rows) else {
      raise UsageError("invalid section summary")
    }
    sections.push(
      Json::object(
        Map([
          ("section", Json(index + 1)),
          ("opening", Json(self.slot(w.opening))),
          ("closing", Json(self.slot(w.closing))),
          ("status", Json(code)),
          ("opening_status", Json(left.status)),
          ("closing_status", Json(right.status)),
          ("anchor", Json::array(shifts)),
          ("checks", detail["checks"]),
          ("samples", detail["samples"]),
        ]),
      ),
    )
    for row in rows {
      guard row is Object(fields) &&
        fields["decision"] is String(decision) &&
        fields["board"] is String(board) &&
        fields["slot"] is String(slot) else {
        raise UsageError("invalid sample decision")
      }
      if decision == "PASS" {
        continue
      }
      let list = if decision == "HOLD" { held } else { review }
      if !list.contains(board) {
        list.push(board)
      }
      if !todo.contains(board) {
        todo.push(board)
      }
      let action = if decision == "HOLD" {
        "CHECK_BENCH_FIRST"
      } else {
        "RECHECK_BOARD"
      }
      retest.write_string(
        [
          (index + 1).to_string(),
          slot,
          board,
          fields["attempt"].stringify(),
          decision,
          action,
          fields["series_status"].stringify(),
        ].join(",") +
        "\n",
      )
    }
  }
  (
    status,
    Json::object(
      Map([
        ("format", Json("moonscpi-screen-report-v2")),
        ("index_sha256", Json(pin)),
        ("status", Json(status)),
        ("reference", Json(self.boards[0])),
        (
          "anchor_status",
          if inputs.is_empty() {
            Json::null()
          } else {
            Json(inputs[0].status)
          },
        ),
        ("sections", Json::array(sections)),
        ("distinct_boards", Json(counts.length())),
        ("hold_boards", Json::array(held.map(s => Json(s)))),
        ("review_boards", Json::array(review.map(s => Json(s)))),
        ("retest_boards", Json::array(todo.map(s => Json(s)))),
      ]),
    ),
  )
}

///|
fn ScreenPlan::instruction(self : ScreenPlan, i : Int32) -> Json {
  Json::object(
    Map([
      ("slot", Json(self.slot(i))),
      ("board", Json(self.boards[i])),
      (
        "role",
        Json(
          if self.boards[i] == self.boards[0] {
            "reference"
          } else {
            "sample"
          },
        ),
      ),
    ]),
  )
}

///|
async fn interval_plan(file : String, pin : String?) -> (ScreenPlan, String) {
  let bytes = read_bytes(file, 65536)
  let digest = sha256(bytes[:])
  if pin is Some(expected) && digest != expected {
    raise UsageError("screen plan SHA-256 mismatch")
  }
  let plan = screen_plan(
    @json.parse(
      @utf8.decode(bytes[:], ignore_bom=true)[:],
      reject_duplicate_keys=true,
      preserve_number_repr=true,
    ),
  )
  guard !plan.windows.is_empty() else {
    raise UsageError("guided screening requires a v2 plan")
  }
  (plan, digest)
}

///|
async fn screen_order(file : String) -> Int32 {
  let (plan, digest) = interval_plan(file, None)
  let rows = []
  for i in 0..<plan.boards.length() {
    rows.push(plan.instruction(i))
  }
  line(
    Json::object(
      Map([("plan_sha256", Json(digest)), ("order", Json::array(rows))]),
    ).stringify(),
  )
  0
}

///|
/// A provisional, read-only inspection. Never open a connection or approve evidence.
async fn screen_next(root : String, file : String, pin : String) -> Int32 {
  let (plan, digest) = interval_plan(file, Some(pin))
  let pins = Map([])
  let mut missing = false
  plan.check_slots(root)
  for slot in plan.slots {
    let folder = root + "/" + slot
    if !@fs.exists(folder[:]) {
      missing = true
      continue
    }
    guard !missing else { raise UsageError("screen slot gap before " + slot) }
    let path = folder + "/report.json"
    guard @fs.exists(path[:]) else {
      raise UsageError("unfinished slot " + slot + "; inspect series-status")
    }
    pins[slot] = Json(sha256(read_bytes(path, 16777216)[:]))
  }
  let inputs = plan.replay(root, pins, partial=true)
  let n = inputs.length()
  let (code, summary) = plan.sections(
    inputs,
    "",
    StringBuilder(),
    StringBuilder(),
  )
  guard summary is Object(f) && f["sections"] is Array(sections) else {
    raise UsageError("invalid screening progress")
  }
  let mut stop = code == 1
  if n > 0 {
    let first = inputs[0]
    stop = stop || first.status != 0
    for name, rule in plan.limits {
      let xs = first.series.values[name]
      stop = stop || rule.reference(xs[:], xs[:]).before_outside
    }
  }
  let pending = plan.pending_slots(n)
  let done = n == plan.slots.length()
  let action = if stop { "STOP" } else if done { "INDEX" } else { "COLLECT" }
  line(
    Json::object(
      Map([
        ("plan_sha256", Json(digest)),
        ("completed_slots", Json(n)),
        ("closed_sections", Json(sections.length())),
        ("pending_samples", Json::array(pending)),
        ("hold_boards", f["hold_boards"]),
        ("review_boards", f["review_boards"]),
        ("action", Json(action)),
        ("next", if done || stop { Json::null() } else { plan.instruction(n) }),
      ]),
    ).stringify(),
  )
  if stop {
    1
  } else {
    0
  }
}

///|
async fn ScreenPlan::check_slots(self : ScreenPlan, root : String) -> Unit {
  if self.windows.is_empty() {
    return
  }
  let entries = @fs.readdir(root[:])
  for name in entries {
    if (name.has_prefix("sample-") || name.has_prefix("check-")) &&
      !self.slots.contains(name) {
      raise UsageError("unexpected screening slot " + name)
    }
  }
}

///|
fn ScreenPlan::pending_slots(plan : ScreenPlan, n : Int32) -> Array[Json] {
  let pending = []
  for w in plan.windows {
    if w.opening < n && w.closing >= n {
      for i in (w.opening + 1)..<n {
        pending.push(Json(plan.slot(i)))
      }
    }
  }
  pending
}
