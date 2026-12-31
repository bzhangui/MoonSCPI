///|
/// Parsed batch completion marker. Check each board against its replayed
/// session, even if the caller only needs one board from the batch.
struct BatchSummary {
  rows : Map[String, Json]
  start : Double
  finish : Double
}

///|
fn batch_timestamp(n : Double) -> Bool {
  n >= 0.0 && n <= 9007199254740991.0 && n.to_int64().to_double() == n
}

///|
/// Validate the marker's aggregate counts and board order before reading any
/// sessions. Simulated historical fixtures may have both timestamps at zero.
pub fn Batch::validate_summary(
  self : Batch,
  fields : Map[String, Json],
) -> BatchSummary raise ScpiError {
  guard fields.get("format") == Some(Json("moonscpi-batch-v1")) &&
    fields.get("name") == Some(Json(self.name)) &&
    fields.get("started_unix_ms") is Some(Number(start, repr=_)) &&
    fields.get("finished_unix_ms") is Some(Number(finish, repr=_)) &&
    batch_timestamp(start) &&
    batch_timestamp(finish) &&
    finish >= start &&
    fields.get("boards") is Some(Array(items)) &&
    items.length() == self.boards.length() else {
    raise TraceError("invalid batch completion marker")
  }
  let rows = Map([])
  let mut errors = 0
  let mut failures = 0
  for i, board in self.boards {
    guard items[i] is Object(row) &&
      row.get("id") == Some(Json(board.id)) &&
      row.get("archive") == Some(Json("board-" + board.id)) else {
      raise TraceError(
        "batch completion marker does not match board " + board.id,
      )
    }
    match row.get("status") {
      Some(Number(0.0, repr=_)) => ()
      Some(Number(1.0, repr=_)) => errors += 1
      Some(Number(2.0, repr=_)) => failures += 1
      _ => raise TraceError("invalid batch board status: " + board.id)
    }
    rows[board.id] = items[i]
  }
  let status = if errors > 0 { 1 } else if failures > 0 { 2 } else { 0 }
  guard fields.get("status") == Some(Json(status)) &&
    fields.get("errors") == Some(Json(errors)) &&
    fields.get("out_of_range") == Some(Json(failures)) &&
    fields.get("passed") == Some(Json(items.length() - errors - failures)) else {
    raise TraceError("inconsistent batch totals")
  }
  { rows, start, finish, }
}

///|
/// Require both the recomputed board result and a session inside the batch.
pub fn BatchSummary::verify_result(
  self : BatchSummary,
  id : String,
  result : Json,
  session : Map[String, Json],
) -> Unit raise ScpiError {
  guard self.rows.get(id) == Some(result) &&
    session.get("started_unix_ms") is Some(Number(start, repr=_)) &&
    session.get("finished_unix_ms") is Some(Number(finish, repr=_)) &&
    batch_timestamp(start) &&
    batch_timestamp(finish) &&
    self.start <= start &&
    start <= finish &&
    finish <= self.finish else {
    raise TraceError("inconsistent batch summary for board " + id)
  }
}
