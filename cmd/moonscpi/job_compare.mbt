///|
fn work_order_rate(report : JobReport) -> Json {
  let (passed, regressions, errors) = report.counts()
  let total = passed + regressions + errors
  Json::object(
    Map([
      ("work_order", Json(report.work_order)),
      ("job_sha256", Json(report.job_sha256)),
      ("passed", Json(passed)),
      ("total", Json(total)),
      ("pass_rate", Json(passed.to_double() / total.to_double())),
    ]),
  )
}

///|
async fn JobProof::read_group(
  self : JobProof,
  group : JobGroupReport,
) -> (BatchArchive, @scpi.Tolerances) {
  let bytes = (self.read)(group.zip(), MAX_EVIDENCE_BYTES)
  guard sha256(bytes[:]) == group.zip_sha256 else {
    raise UsageError(
      "work order evidence changed during comparison: " + group.zip(),
    )
  }
  let reader : EvidenceReader = {
    files: read_evidence_zip(bytes[:]),
    visited: Map([]),
  }
  let limits = reader.get("comparison/tolerances.json", 65536)
  let tolerances = @scpi.Tolerances::parse(
    @utf8.decode(limits[:], ignore_bom=true)[:],
  )
  (reader.load_batch("current"), tolerances)
}

///|
fn compare_job_scope(
  before : JobGroupReport,
  after : JobGroupReport,
  old : JobRow?,
  new : JobRow?,
) -> String? {
  guard old is Some(old) && new is Some(new) else {
    return Some("missing_board")
  }
  if old.dut.serial != new.dut.serial {
    Some("serial_changed")
  } else if old.dut.firmware != new.dut.firmware {
    Some("dut_firmware_changed")
  } else if before.group.approval.sha256 != after.group.approval.sha256 ||
    before.group.approval.selector != after.group.approval.selector {
    Some("approved_baseline_changed")
  } else {
    None
  }
}

///|
fn job_diff_row(
  group : String,
  id : String,
  before : JobRow?,
  after : JobRow?,
  reason : String?,
  diff : @scpi.ReadingsDiff?,
  configuration_fields~ : Array[String] = [],
) -> (Int32, Json) {
  let status = match diff {
    Some(diff) if diff.incomparable > 0 => 1
    Some(diff) if diff.beyond_tolerance > 0 ||
      diff.verdict_changes > 0 ||
      before.map(row => row.status) != after.map(row => row.status) => 2
    Some(_) => 0
    None => 1
  }
  let fields = Map([
    ("group", Json(group)),
    ("board", Json(id)),
    ("status", Json(status)),
    ("before", before.map(JobRow::json).unwrap_or(Json::null())),
    ("after", after.map(JobRow::json).unwrap_or(Json::null())),
    ("reason", reason.map(value => Json(value)).unwrap_or(Json::null())),
    ("readings", diff.map(@scpi.ReadingsDiff::to_json).unwrap_or(Json::null())),
  ])
  if !configuration_fields.is_empty() {
    fields["configuration_fields"] = Json::array(
      configuration_fields.map(name => Json(name)),
    )
  }
  (status, Json::object(fields))
}

///|
async fn compare_job_group(
  before : JobProof,
  after : JobProof,
  left : JobGroupReport,
  right : JobGroupReport,
  rows : Array[(Int32, Json)],
) -> Unit {
  let (previous, tolerances) = before.read_group(left)
  let (current, _) = after.read_group(right)
  let left_rows = Map::from_array(
    left.boards.map(board => (board.board.to_lower(), board)),
  )
  let right_rows = Map::from_array(
    right.boards.map(board => (board.board.to_lower(), board)),
  )
  for pair in align_boards(previous.batch, current.batch) {
    let (id, old_board, new_board) = pair
    let old = left_rows.get(id.to_lower())
    let new = right_rows.get(id.to_lower())
    let reason = compare_job_scope(left, right, old, new)
    if reason is None &&
      old_board is Some(old_board) &&
      new_board is Some(new_board) {
      let old_report = previous.plan.evaluate(previous.read_trace(old_board))
      let new_report = current.plan.evaluate(current.read_trace(new_board))
      if old_report.configuration_issue(new_report) is Some((reason, names)) {
        rows.push(
          job_diff_row(
            left.group.id,
            id,
            old,
            new,
            Some(reason),
            None,
            configuration_fields=names,
          ),
        )
        continue
      }
      if old is Some(old_row) &&
        new is Some(new_row) &&
        (old_row.status == 1 || new_row.status == 1) {
        let (reason, fields) = if old_row.outcome == "configuration_changed" {
          (old_row.outcome, old_row.configuration_fields)
        } else if new_row.outcome == "configuration_changed" {
          (new_row.outcome, new_row.configuration_fields)
        } else {
          ("measurement_error", [])
        }
        rows.push(
          job_diff_row(
            left.group.id,
            id,
            old,
            new,
            Some(reason),
            None,
            configuration_fields=fields,
          ),
        )
        continue
      }
      let diff = previous.plan.compare_readings(
        current.plan,
        old_report.readings[:],
        new_report.readings[:],
        tolerances,
      )
      let note = if diff.incomparable > 0 {
        Some("incomparable_readings")
      } else {
        None
      }
      rows.push(job_diff_row(left.group.id, id, old, new, note, Some(diff)))
    } else {
      rows.push(job_diff_row(left.group.id, id, old, new, reason, None))
    }
  }
}

///|
async fn compare_jobs(
  before_path : String,
  after_path : String,
  catalog : String,
) -> Int32 {
  let before = open_job_proof(before_path, catalog)
  let after = open_job_proof(after_path, catalog)
  let remaining = Map::from_array(
    after.report.groups.map(group => (group.group.id.to_lower(), group)),
  )
  let rows = []
  for group in before.report.groups {
    let key = group.group.id.to_lower()
    if remaining.get(key) is Some(candidate) {
      compare_job_group(before, after, group, candidate, rows)
      remaining.remove(key)
    } else {
      for board in group.boards {
        rows.push(
          job_diff_row(
            group.group.id,
            board.board,
            Some(board),
            None,
            Some("missing_current_group"),
            None,
          ),
        )
      }
    }
  }
  for _, group in remaining {
    for board in group.boards {
      rows.push(
        job_diff_row(
          group.group.id,
          board.board,
          None,
          Some(board),
          Some("missing_baseline_group"),
          None,
        ),
      )
    }
  }
  let mut incomparable = 0
  let mut changed = 0
  for row in rows {
    let (status, _) = row
    if status == 1 {
      incomparable += 1
    }
    if status == 2 {
      changed += 1
    }
  }
  let status = if incomparable > 0 { 1 } else if changed > 0 { 2 } else { 0 }
  line(
    Json::object(
      Map([
        ("format", Json("moonscpi-job-comparison-v1")),
        ("status", Json(status)),
        ("before", work_order_rate(before.report)),
        ("after", work_order_rate(after.report)),
        ("changed_boards", Json(changed)),
        ("incomparable_boards", Json(incomparable)),
        ("boards", Json::array(rows.map(row => row.1))),
      ]),
    ).stringify(),
  )
  status
}
