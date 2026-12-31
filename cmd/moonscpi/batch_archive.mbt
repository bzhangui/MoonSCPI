///|
struct BatchArchive {
  read : async (String, Int32) -> String
  plan : @scpi.Plan
  plan_source : String
  archive_time : Bool
  summary : @scpi.BatchSummary
  batch : @scpi.Batch
  batch_source : String
  mode : String
  version : String
  timeout_ms : Int32
}

///|
fn parse_marker(
  text : String,
  path : String,
  format : String,
) -> Map[String, Json] raise UsageError {
  let value = @json.parse(text[:], reject_duplicate_keys=true) catch {
    error =>
      raise UsageError(
        "cannot read archive marker " + path + ": " + error.to_string(),
      )
  }
  guard value is Object(fields) &&
    fields.get("format") is Some(String(name)) &&
    name == format else {
    raise UsageError("invalid archive marker: " + path)
  }
  fields
}

///|
async fn BatchArchive::load(path : String) -> BatchArchive {
  BatchArchive::load_from(path, (file, limit) => {
    read_text(path + "/" + file, limit)
  })
}

///|
async fn BatchArchive::load_from(
  path : String,
  read : async (String, Int32) -> String,
) -> BatchArchive {
  let marker = parse_marker(
    read("summary.json", 2097152),
    path + "/summary.json",
    "moonscpi-batch-v1",
  )
  let plan_source = read("plan.json", 131072)
  let batch_source = read("batch.json", 65536)
  let plan = @scpi.Plan::parse(plan_source[:])
  let batch = @scpi.Batch::parse(batch_source[:])
  guard marker.get("mode") is Some(String(mode)) &&
    (mode == "capture" || mode == "replay") &&
    marker.get("tool_version") is Some(String(version)) &&
    !version.is_empty() &&
    marker.get("timeout_ms") is Some(Number(timeout, repr=_)) &&
    timeout >= 1.0 &&
    timeout <= 60000.0 &&
    timeout.to_int().to_double() == timeout else {
    raise UsageError("batch completion marker does not match " + path)
  }
  let summary = batch.validate_summary(marker) catch {
    e => raise UsageError(e.message() + ": " + path)
  }
  {
    read,
    archive_time: false,
    summary,
    plan,
    plan_source,
    batch,
    batch_source,
    version,
    mode,
    timeout_ms: timeout.to_int(),
  }
}

///|
async fn BatchArchive::read_session(
  self : BatchArchive,
  board : @scpi.Board,
) -> (@scpi.Trace, @scpi.Report) {
  let folder = "board-" + board.id
  let marker = folder + "/session.json"
  let session = parse_marker(
    (self.read)(marker, 2097152),
    marker,
    "moonscpi-session-v1",
  )
  let snapshot = (self.read)(folder + "/plan.json", 131072)
  guard snapshot == self.plan_source else {
    raise UsageError(
      "board plan does not match the batch snapshot: " + board.id,
    )
  }
  let data = (self.read)(folder + "/trace.json", 12582912)
  let trace = @scpi.Trace::parse(data[:])
  let report = if self.archive_time {
    self.plan.evaluate_v293_archive(trace)
  } else {
    self.plan.evaluate(trace)
  }
  verify_session(
    session,
    marker,
    report,
    version=self.version,
    mode=self.mode,
    planned=self.plan.requests().length(),
    recorded=trace.exchanges.length(),
    timeout_ms=self.timeout_ms,
  )
  self.summary.verify_result(
    board.id,
    BoardResult::from_report(board.id, report).to_json(),
    session,
  ) catch {
    e => raise UsageError(e.message())
  }
  (trace, report)
}

///|
async fn replay_batch(source_path : String, target : String) -> Int32 {
  let source = BatchArchive::load(source_path)
  let directory = open_batch_output(
    target,
    source.plan_source,
    source.batch_source,
  )
  defer directory.close()
  let started = @env.now()
  let results = []
  let planned = source.plan.requests().length()
  for board in source.batch.boards {
    let (trace, report) = source.read_session(board)
    let session = open_archive(
      target + "/board-" + board.id,
      source.plan_source,
    )
    defer session.directory.close()
    session.finish(trace, report, planned, source.timeout_ms, mode="replay")
    results.push(BoardResult::from_report(board.id, report))
  }
  finish_batch(
    directory,
    target,
    source.batch.name,
    results,
    started,
    source.timeout_ms,
    "replay",
  )
}
