///|
/// A position is identified by both its slot and its physical board label.
/// Multiple positions may intentionally use the same board.
pub struct LotSlot {
  slot : String
  board : String
  reference : Bool
}

///|
pub fn LotSlot::confirm(
  self : LotSlot,
  slot : String,
  board : String,
) -> Unit raise ScpiError {
  guard slot == self.slot && board == self.board else {
    raise PlanError(
      "lot confirmation mismatch: expected " + self.slot + " " + self.board,
    )
  }
}

///|
/// Schedule one shared reference between adjacent sections, including a short last section.
pub fn lot_order(
  reference : String,
  samples : ArrayView[String],
  every : Int32,
) -> Array[LotSlot] raise ScpiError {
  let windows = screen_windows(samples.length(), every)
  guard retest_board_id(reference) else {
    raise PlanError("invalid reference board")
  }
  let order : Array[LotSlot] = [
    { slot: "before", board: reference, reference: true, },
  ]
  for w in windows {
    for n in w.first_sample..<(w.last_sample + 1) {
      let board = samples[n - 1]
      guard board != reference && retest_board_id(board) else {
        raise PlanError("invalid sample board")
      }
      order.push({ slot: "sample-" + n.to_string(), board, reference: false, })
    }
    let slot = if w.last_sample == samples.length() {
      "after"
    } else {
      "check-" + w.last_sample.to_string()
    }
    order.push({ slot, board: reference, reference: true, })
  }
  order
}

///|
/// Committed rounds include failed archives. A stopped lot still shows uncollected work.
pub struct LotProgress {
  action : String
  planned_rounds : Int32
  archived_rounds : Int32
  remaining_rounds : Int32
  next_round : Int32?
}

///|
/// A partial series with all rounds committed still needs to finalize its report.
pub fn lot_progress(
  slots : Int32,
  rounds : Int32,
  completed : Int32,
  partial : Int32?,
  stopped~ : Bool = false,
  blocked~ : Bool = false,
) -> LotProgress raise ScpiError {
  guard slots >= 3 &&
    slots <= 65 &&
    rounds >= 2 &&
    rounds <= 128 &&
    completed >= 0 &&
    completed <= slots else {
    raise PlanError("invalid lot size or progress")
  }
  if partial is Some(n) && (completed == slots || n < 0 || n > rounds) {
    raise PlanError("invalid partial lot series")
  }
  guard !blocked || partial.unwrap_or(0) > 0 else {
    raise PlanError("blocked series must have a failure archive")
  }
  let planned = slots * rounds
  let archived = completed * rounds + partial.unwrap_or(0)
  let action = if stopped {
    "STOP"
  } else if completed == slots {
    "FINISH"
  } else if blocked || partial == Some(rounds) {
    "FINALIZE"
  } else if partial is Some(_) {
    "RESUME"
  } else {
    "COLLECT"
  }
  let next_round = if action == "RESUME" || action == "COLLECT" {
    Some(partial.unwrap_or(0) + 1)
  } else {
    None
  }
  {
    action,
    planned_rounds: planned,
    archived_rounds: archived,
    remaining_rounds: planned - archived,
    next_round,
  }
}
