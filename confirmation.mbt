///|
/// A confirmation is a new measurement, never an edit to the original result.
/// Both sample numbers exclude the reference readings and start at one.
pub struct ConfirmationTask {
  original_sample : Int32
  sample : Int32
  board : String
  trigger : String
}

///|
/// Keep every occurrence. Schedule mandatory reviews before optional warnings.
/// A stopped lot must be recovered before it can enter this queue.
pub fn confirmation_queue(
  boards : ArrayView[String],
  findings : ArrayView[String],
  include_watch~ : Bool = false,
) -> Array[ConfirmationTask] raise ScpiError {
  guard boards.length() >= 1 &&
    boards.length() <= 32 &&
    boards.length() == findings.length() else {
    raise PlanError("expected 1..32 paired confirmation findings")
  }
  let tasks : Array[ConfirmationTask] = []
  for trigger in ["REVIEW", "WATCH"] {
    if trigger == "WATCH" && !include_watch {
      break
    }
    for i, board in boards {
      guard retest_board_id(board) &&
        findings[i] is ("PASS" | "WATCH" | "REVIEW") else {
        raise PlanError("expected valid board and completed screening")
      }
      if findings[i] == trigger {
        tasks.push({
          original_sample: i + 1,
          sample: tasks.length() + 1,
          board,
          trigger,
        })
      }
    }
  }
  tasks
}

///|
/// Report the transition without treating an unqualified reading as a pass.
pub fn ConfirmationTask::outcome(
  self : ConfirmationTask,
  latest : String,
) -> String raise ScpiError {
  match (self.trigger, latest) {
    ("REVIEW", "PASS") => "PASS_AFTER_REVIEW"
    ("REVIEW", "WATCH") => "WATCH_AFTER_REVIEW"
    ("REVIEW", "REVIEW") => "REVIEW_AGAIN"
    ("WATCH", "PASS") => "WATCH_CLEARED"
    ("WATCH", "WATCH") => "WATCH_AGAIN"
    ("WATCH", "REVIEW") => "NEW_REVIEW"
    ("WATCH" | "REVIEW", "PENDING" | "FAILED" | "HOLD" | "UNTESTED") =>
      "UNRESOLVED"
    _ => raise PlanError("invalid confirmation result")
  }
}
