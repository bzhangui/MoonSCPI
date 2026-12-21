///|
/// One scheduled position across consecutive stopped lots. The first entry
/// is the original slot. Later slots count samples only, never references.
pub struct RecoveryHistory {
  board : String
  slots : Array[Int32]
  observations : Array[String]
  decision : String
  next_sample : Int32?
}

///|
/// Compose queues produced by recovery_queue, in chronological order.
/// A closed PASS retires just that occurrence. Only the last lot may be
/// complete, and a REVIEW in a complete lot is not an invitation to retry.
/// The caller must verify checkpoint ancestry and reference evidence.
pub fn recovery_history(
  attempts : ArrayView[Array[RecoveryRow]],
) -> Array[RecoveryHistory] raise ScpiError {
  guard attempts.length() >= 1 && attempts.length() <= 9 else {
    raise PlanError("expected original lot and at most eight recoveries")
  }
  let original = attempts[0]
  let slots : Array[Array[Int32]] = original.map(_ => [])
  let history : Array[Array[String]] = original.map(_ => [])
  let mut active = Array::makei(original.length(), i => i)
  let mut stopped = false
  for i, rows in attempts {
    guard rows.length() == active.length() && (i == 0 || stopped) else {
      raise PlanError("cannot skip positions or extend a completed lot")
    }
    // The caller may have sliced, reordered or combined multiple queues.
    let queue = recovery_queue(
      rows.map(r => r.board)[:],
      rows.map(r => r.original)[:],
    )
    let remaining = []
    stopped = false
    for j, row in rows {
      let pos = active[j]
      guard row.sample == j + 1 &&
        row.board == original[pos].board &&
        row.recovery_sample == queue[j].recovery_sample else {
        raise PlanError("inconsistent recovery slot or board")
      }
      slots[pos].push(row.sample)
      history[pos].push(row.original)
      if row.original != "PASS" {
        remaining.push(pos)
        if row.original != "REVIEW" {
          stopped = true
        }
      }
    }
    active = remaining
  }
  let positions : Array[Int32?] = Array::make(original.length(), None)
  if stopped {
    for i, pos in active {
      positions[pos] = Some(i + 1)
    }
  }
  let result = []
  for pos, row in original {
    let observations = history[pos]
    let decision = match observations[observations.length() - 1] {
      "PASS" => "PASS"
      "REVIEW" => "REVIEW"
      _ => "HOLD"
    }
    result.push({
      board: row.board,
      slots: slots[pos],
      observations,
      decision,
      next_sample: positions[pos],
    })
  }
  result
}
