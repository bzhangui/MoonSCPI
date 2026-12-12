///|
struct BatchDiff {
  baseline : BatchArchive
  current : BatchArchive
  tolerances : @scpi.Tolerances
}

///|
fn align_boards(
  before : @scpi.Batch,
  after : @scpi.Batch,
) -> Array[(String, @scpi.Board?, @scpi.Board?)] {
  let remaining : Map[String, @scpi.Board] = Map([])
  for board in after.boards {
    remaining[board.id.to_lower()] = board
  }
  let pairs = []
  for board in before.boards {
    let key = board.id.to_lower()
    pairs.push((board.id, Some(board), remaining.get(key)))
    remaining.remove(key)
  }
  for board in after.boards {
    if remaining.contains(board.id.to_lower()) {
      pairs.push((board.id, None, Some(board)))
    }
  }
  pairs
}

///|
async fn BatchArchive::board_report(
  self : BatchArchive,
  board : @scpi.Board?,
) -> @scpi.Report? {
  match board {
    Some(board) => Some(self.plan.evaluate(self.read_trace(board)))
    None => None
  }
}

///|
fn compare_source(board : @scpi.Board?, report : @scpi.Report?) -> Json {
  if board is Some(board) && report is Some(report) {
    let fields = Map([
      ("id", Json(board.id)),
      ("trace", Json("board-" + board.id + "/trace.json")),
      (
        "identity",
        report.identity.map(value => Json(value)).unwrap_or(Json::null()),
      ),
      ("status", Json(report.status())),
      (
        "failure",
        report.failure.map(value => Json(value)).unwrap_or(Json::null()),
      ),
    ])
    if report.configuration_json() is Some(configuration) {
      fields["configuration"] = configuration
    }
    Json::object(fields)
  } else {
    Json::null()
  }
}

///|
async fn BatchDiff::compare_board(
  self : BatchDiff,
  emit : async (String, Json) -> Unit,
  id : String,
  before : @scpi.Board?,
  after : @scpi.Board?,
) -> (Int32, Json) {
  let baseline = self.baseline.board_report(before)
  let current = self.current.board_report(after)
  let baseline_rows = baseline.map(report => report.readings[:]).unwrap_or([])
  let current_rows = current.map(report => report.readings[:]).unwrap_or([])
  let configuration = match (baseline, current) {
    (Some(baseline), Some(current)) => baseline.configuration_issue(current)
    _ => None
  }
  let diff = if configuration is None {
    Some(
      self.baseline.plan.compare_readings(
        self.current.plan,
        baseline_rows,
        current_rows,
        self.tolerances,
      ),
    )
  } else {
    None
  }
  let baseline_status = baseline.map(report => report.status())
  let current_status = current.map(report => report.status())
  let reason = if baseline is None {
    Some("missing_baseline_board")
  } else if current is None {
    Some("missing_current_board")
  } else if configuration is Some((reason, _)) {
    Some(reason)
  } else if baseline_status == Some(1) || current_status == Some(1) {
    Some("measurement_error")
  } else if diff is Some(readings) && readings.incomparable > 0 {
    Some("incomparable_readings")
  } else {
    None
  }
  let status = if reason is Some(_) {
    1
  } else if diff is Some(readings) &&
    (
      readings.beyond_tolerance > 0 ||
      readings.verdict_changes > 0 ||
      baseline_status != current_status
    ) {
    2
  } else {
    0
  }
  let report_name = "board-" + id + ".json"
  let fields = Map([
    ("id", Json(id)),
    ("status", Json(status)),
    ("reason", reason.map(value => Json(value)).unwrap_or(Json::null())),
    ("baseline", compare_source(before, baseline)),
    ("current", compare_source(after, current)),
    ("readings", diff.map(@scpi.ReadingsDiff::to_json).unwrap_or(Json::null())),
  ])
  if configuration is Some((_, names)) {
    fields["configuration_fields"] = Json::array(names.map(name => Json(name)))
  }
  let report = Json::object(fields)
  emit(report_name, report)
  (
    status,
    Json::object(
      Map([
        ("id", Json(id)),
        ("status", Json(status)),
        ("report", Json(report_name)),
      ]),
    ),
  )
}

///|
async fn diff_batches(
  baseline : String,
  current : String,
  folder : String,
  tolerance_path : String?,
) -> Int32 {
  let tolerance_source = match tolerance_path {
    Some(path) => read_text(path, 65536)
    None => "{}\n"
  }
  let tolerances = @scpi.Tolerances::parse(tolerance_source[:])
  let input = {
    baseline: BatchArchive::load(baseline),
    current: BatchArchive::load(current),
    tolerances,
  }
  let directory = new_output_directory(folder)
  defer directory.close()
  write_artifact(directory, "tolerances.json", tolerance_source)
  let (status, summary) = input.compute(baseline, current, VERSION, (file, json) => {
    write_artifact(directory, file, json.stringify() + "\n")
  })
  publish_manifest(directory, folder, "summary.json", summary)
  line(summary.stringify())
  status
}

///|
async fn BatchDiff::compute(
  self : BatchDiff,
  baseline_ref : String,
  current_ref : String,
  version : String,
  emit : async (String, Json) -> Unit,
) -> (Int32, Json) {
  let boards = []
  let mut changed = 0
  let mut incomparable = 0
  for pair in align_boards(self.baseline.batch, self.current.batch) {
    let (id, before, after) = pair
    let (status, board) = self.compare_board(emit, id, before, after)
    match status {
      1 => incomparable += 1
      2 => changed += 1
      _ => ()
    }
    boards.push(board)
  }
  let status = if incomparable > 0 { 1 } else if changed > 0 { 2 } else { 0 }
  let summary = Json::object(
    Map([
      ("format", Json("moonscpi-batch-diff-v1")),
      ("tool_version", Json(version)),
      ("baseline", Json(baseline_ref)),
      ("current", Json(current_ref)),
      ("status", Json(status)),
      ("passed", Json(boards.length() - changed - incomparable)),
      ("changed", Json(changed)),
      ("incomparable", Json(incomparable)),
      ("boards", Json::array(boards)),
    ]),
  )
  (status, summary)
}
