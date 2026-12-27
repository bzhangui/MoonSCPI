///|
/// A position keeps its source identity across all confirmation attempts.
/// Slots are one-based positions within each attempt, excluding references.
pub struct ConfirmationHistory {
  task : ConfirmationTask
  slots : Array[Int32]
  observations : Array[String]
  outcome : String
  next_sample : Int32?
}

///|
/// Fold the qualified findings of each attempt in schedule order.
/// Each new attempt must cover the unresolved suffix of the previous one.
/// Even a REVIEW is final once bracketed by valid references.
pub fn confirmation_history(
  tasks : ArrayView[ConfirmationTask],
  attempts : ArrayView[Array[String]],
) -> Array[ConfirmationHistory] raise ScpiError {
  guard tasks.length() >= 1 &&
    tasks.length() <= 32 &&
    attempts.length() >= 1 &&
    attempts.length() <= 9 else {
    raise PlanError("expected 1..32 tasks and 1..9 confirmation attempts")
  }
  let used = Array::make(33, false)
  let mut last = 0
  let mut warnings = false
  for i, t in tasks {
    if !warnings && t.trigger == "WATCH" {
      warnings = true
      last = 0
    }
    guard t.sample == i + 1 &&
      retest_board_id(t.board) &&
      t.original_sample > last &&
      t.original_sample <= 32 &&
      !used[t.original_sample] &&
      t.trigger == (if warnings { "WATCH" } else { "REVIEW" }) else {
      raise PlanError("invalid confirmation task order")
    }
    used[t.original_sample] = true
    last = t.original_sample
  }
  let observations : Array[Array[String]] = Array::makei(tasks.length(), _ => [])
  let slots : Array[Array[Int32]] = Array::makei(tasks.length(), _ => [])
  let mut closed = 0
  for batch in attempts {
    guard !batch.is_empty() && batch.length() == tasks.length() - closed else {
      raise PlanError("confirmation attempt skips or repeats tasks")
    }
    let offset = closed
    let mut tail = ""
    for i, finding in batch {
      let valid = match finding {
        "PASS" | "WATCH" | "REVIEW" | "FAILED" | "HOLD" | "PENDING" =>
          tail == ""
        "UNTESTED" => true
        _ => false
      }
      guard valid else { raise PlanError("invalid confirmation findings") }
      if finding is ("PASS" | "WATCH" | "REVIEW") {
        closed += 1
      } else {
        tail = finding
      }
      observations[offset + i].push(finding)
      slots[offset + i].push(i + 1)
    }
  }
  let rows = []
  for i, task in tasks {
    let values = observations[i]
    rows.push({
      task,
      slots: slots[i],
      observations: values,
      outcome: task.outcome(values[values.length() - 1]),
      next_sample: if i < closed {
        None
      } else {
        Some(i - closed + 1)
      },
    })
  }
  rows
}
