///|
fn retest_board_id(board : String) -> Bool {
  board.length() <= 64 &&
  board.iter().next() is Some(first) &&
  is_id_char(first) &&
  board.iter().all(c => is_id_char(c) || c == '-' || c == '_')
}

///|
/// Consolidate repeated findings without counting later passes as clearance.
pub struct RetestTask {
  board : String
  held_slots : Array[Int32]
  review_slots : Array[Int32]
}

///|
/// Slot numbers count measured boards, excluding the intervening references.
pub fn retest_queue(
  boards : ArrayView[String],
  decisions : ArrayView[String],
) -> Array[RetestTask] raise ScpiError {
  guard boards.length() >= 1 &&
    boards.length() <= 32 &&
    boards.length() == decisions.length() else {
    raise PlanError("expected 1..32 paired screening results")
  }
  let tasks : Array[RetestTask] = []
  let seen = Map([])
  for i, board in boards {
    guard retest_board_id(board) else {
      raise PlanError("invalid retest board")
    }
    let decision = decisions[i]
    if decision == "PASS" {
      continue
    }
    if !seen.contains(board) {
      seen[board] = tasks.length()
      tasks.push({ board, held_slots: [], review_slots: [], })
    }
    let task = tasks[seen[board]]
    match decision {
      "HOLD" => task.held_slots.push(i + 1)
      "REVIEW" => task.review_slots.push(i + 1)
      _ => raise PlanError("invalid screening decision")
    }
  }
  tasks
}

///|
/// A HOLD has no valid relative result. A new pass never erases a prior REVIEW.
pub fn RetestTask::outcome(
  self : RetestTask,
  latest : String,
) -> String raise ScpiError {
  guard !self.held_slots.is_empty() || !self.review_slots.is_empty() else {
    raise PlanError("missing retest cause")
  }
  match latest {
    "HOLD" => "BENCH_HOLD"
    "REVIEW" =>
      if self.review_slots.is_empty() {
        "NEW_REVIEW"
      } else {
        "REVIEW_AGAIN"
      }
    "PASS" =>
      if self.review_slots.is_empty() {
        "PASS_AFTER_HOLD"
      } else {
        "PASS_AFTER_REVIEW"
      }
    _ => raise PlanError("invalid retest decision")
  }
}

///|
/// Export exactly the approved acquisition settings, replacing only the board identifier.
pub fn SeriesPolicy::rules_for(
  self : SeriesPolicy,
  board : String,
) -> Json raise ScpiError {
  guard retest_board_id(board) else { raise PlanError("invalid retest board") }
  let limits = Map([])
  for rule in self.limits {
    limits[rule.name] = Json::object(
      Map([
        ("max_span_mv", Json(rule.span)),
        ("max_abs_drift_mv", Json(rule.drift)),
        ("max_stddev_mv", Json(rule.deviation)),
      ]),
    )
  }
  Json::object(
    Map([
      ("format", Json("moonscpi-series-v1")),
      ("board", Json(board)),
      ("rounds", Json(self.rounds)),
      ("interval_ms", Json(self.interval_ms)),
      ("limits", Json::object(limits)),
    ]),
  )
}
