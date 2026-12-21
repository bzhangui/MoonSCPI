///|
/// Sample numbers exclude references. Retain each occurrence of a repeated label.
pub struct RecoveryRow {
  sample : Int32
  board : String
  original : String
  recovery_sample : Int32?
}

///|
/// A stopped lot has a prefix of closed measurements. It can end in a held
/// section or an unclosed section, a failed acquisition and unvisited samples.
pub fn recovery_queue(
  boards : ArrayView[String],
  findings : ArrayView[String],
) -> Array[RecoveryRow] raise ScpiError {
  guard boards.length() >= 1 &&
    boards.length() <= 32 &&
    boards.length() == findings.length() else {
    raise PlanError("expected 1..32 paired lot findings")
  }
  let rows : Array[RecoveryRow] = []
  let mut next = 0
  let mut tail = ""
  for i, board in boards {
    guard retest_board_id(board) else {
      raise PlanError("invalid recovery board")
    }
    let original = findings[i]
    let valid = match original {
      "PASS" | "REVIEW" => tail == ""
      "HOLD" => tail == "" || tail == "HOLD"
      "PENDING" => tail == "" || tail == "PENDING"
      "FAILED" => tail == "" || tail == "PENDING"
      "UNTESTED" => true
      _ => false
    }
    guard valid else { raise PlanError("inconsistent recovery sequence") }
    if original != "PASS" && original != "REVIEW" {
      tail = original
    }
    let recovery_sample = if original == "PASS" {
      None
    } else {
      next += 1
      Some(next)
    }
    rows.push({ sample: i + 1, board, original, recovery_sample, })
  }
  rows
}

///|
/// Only a verified closed PASS may be carried forward. A second stop must
/// never convert a missing or unbracketed observation into a pass.
pub fn RecoveryRow::resolve(
  self : RecoveryRow,
  latest : String?,
) -> String raise ScpiError {
  match (self.recovery_sample, latest) {
    (None, None) if self.original == "PASS" => "PASS"
    (Some(_), Some("PASS")) => "PASS"
    (Some(_), Some("REVIEW")) => "REVIEW"
    (Some(_), Some("FAILED" | "PENDING" | "HOLD" | "UNTESTED")) => "HOLD"
    _ => raise PlanError("missing or unexpected recovery observation")
  }
}
