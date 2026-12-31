///|
struct BatchArchive {
  read : async (String, Int32) -> String
  plan : @scpi.Plan
  plan_source : String
  capture_bound : Bool
  writer : String
  started : Double
  digests : Map[String, (Int32, String)]
  summary : @scpi.BatchSummary
  batch : @scpi.Batch
  batch_source : String
  mode : String
  version : String
  timeout_ms : Int32
}

///|
/// The board slot, both input files and the exact response bytes are
/// committed before publishing the batch completion marker.
fn board_binding(
  id : String,
  position : Int32,
  started : Double,
  batch : String,
  plan : String,
  trace : String,
  capture_bound~ : Bool = true,
) -> Json {
  fn digest(text : String) -> Json {
    Json(sha256(@utf8.encode(text[:])[:]))
  }
  Json::object(
    Map([
      ("board", Json(id)),
      ("index", Json(position)),
      ("capture_bound", Json(capture_bound)),
      ("batch_started_unix_ms", Json(started)),
      ("batch_sha256", digest(batch)),
      ("plan_sha256", digest(plan)),
      ("trace_sha256", digest(trace)),
    ]),
  )
}

///|
/// Counts and timestamps in both v1 markers are unsigned decimal integers.
/// Validate the token before converting to Double, including on old archives.
fn validate_marker_numbers(node : Json) -> Unit raise UsageError {
  match node {
    Number(n, repr=Some(token)) => {
      guard token.iter().all(ch => ch >= '0' && ch <= '9') &&
        n <= 9007199254740991.0 else {
        raise UsageError("invalid integer in archive marker")
      }
    }
    Array(items) =>
      for item in items {
        validate_marker_numbers(item)
      }
    Object(fields) =>
      for _, item in fields {
        validate_marker_numbers(item)
      }
    _ => ()
  }
}

///|
fn parse_marker(
  text : String,
  path : String,
  format : String,
) -> Map[String, Json] raise UsageError {
  let value = @json.parse(
    text[:],
    reject_duplicate_keys=true,
    preserve_number_repr=true,
  ) catch {
    error =>
      raise UsageError(
        "cannot read archive marker " + path + ": " + error.to_string(),
      )
  }
  validate_marker_numbers(value) catch {
    error =>
      if format == "moonscpi-session-v1" {
        raise UsageError(
          "inconsistent session metadata: " + path + " (invalid integer)",
        )
      } else {
        raise error
      }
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
  guard marker.get("started_unix_ms") is Some(Number(started, repr=_)) else {
    raise UsageError("missing batch start time")
  }
  let digests = Map([])
  if legacy_rounding(version) || version == "0.29.3" || version == "0.29.4" {
    guard !marker.contains("session_sha256") &&
      !marker.contains("capture_bound") else {
      raise UsageError("conflicting batch version")
    }
  } else {
    guard marker.get("session_sha256") is Some(Array(hashes)) &&
      hashes.length() == batch.boards.length() else {
      raise UsageError("missing board session bindings")
    }
    for index, board in batch.boards {
      guard hashes[index] is String(h) && valid_sha256(h) else {
        raise UsageError("invalid board session digest")
      }
      digests[board.id] = (index, h)
    }
  }
  let capture_bound = if digests.is_empty() {
    false
  } else {
    guard marker.get("capture_bound") is Some(flag) &&
      (flag == Json(true) || (mode == "replay" && flag == Json(false))) else {
      raise UsageError("invalid capture provenance")
    }
    flag == Json(true)
  }
  {
    read,
    capture_bound,
    started,
    digests,
    writer: VERSION,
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
  let raw_session = (self.read)(marker, 2097152)
  let session = parse_marker(raw_session, marker, "moonscpi-session-v1")
  let snapshot = (self.read)(folder + "/plan.json", 131072)
  guard snapshot == self.plan_source else {
    raise UsageError(
      "board plan does not match the batch snapshot: " + board.id,
    )
  }
  let data = (self.read)(folder + "/trace.json", 12582912)
  let trace = @scpi.Trace::parse(data[:])
  // The capture and the comparison can have different writer versions.
  // Validate the recorded session first, then reconstruct the requested view.
  fn evaluate(version : String) -> @scpi.Report raise {
    if version == "0.29.3" {
      self.plan.evaluate_v293_archive(trace)
    } else if version == "0.29.2" {
      self.plan.evaluate_legacy_archive(trace)
    } else if legacy_rounding(version) {
      self.plan.evaluate_original_archive(trace)
    } else {
      self.plan.evaluate(trace)
    }
  }
  let report = evaluate(self.version)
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
  if self.digests.get(board.id) is Some((position, digest)) {
    guard session.get("binding") ==
      Some(
        board_binding(
          board.id,
          position,
          self.started,
          self.batch_source,
          self.plan_source,
          data,
          capture_bound=self.capture_bound,
        ),
      ) &&
      sha256(@utf8.encode(raw_session[:])[:]) == digest else {
      raise UsageError("board session binding mismatch: " + board.id)
    }
  } else if session.contains("binding") {
    raise UsageError("unexpected binding on legacy session")
  }
  (
    trace,
    if self.version == self.writer {
      report
    } else {
      evaluate(self.writer)
    },
  )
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
  for index, board in source.batch.boards {
    let (trace, report) = source.read_session(board)
    let session = open_archive(
      target + "/board-" + board.id,
      source.plan_source,
    )
    defer session.directory.close()
    let binding = board_binding(
      board.id,
      index,
      started.to_double(),
      source.batch_source,
      source.plan_source,
      trace.to_json().stringify() + "\n",
      capture_bound=source.capture_bound,
    )
    let digest = session.finish(
      trace,
      report,
      planned,
      source.timeout_ms,
      mode="replay",
      binding~,
    )
    results.push(
      BoardResult::from_report(
        board.id,
        report,
        session_digest=digest,
        capture_bound=source.capture_bound,
      ),
    )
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
