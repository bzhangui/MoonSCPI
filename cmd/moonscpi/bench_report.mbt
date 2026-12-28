///|
struct JobComparison {
  status : Int32
  file : String
  reason : String?
  configuration_fields : Array[String]
}

///|
struct JobRow {
  board : String
  dut : JobDut
  outcome : String
  status : Int32
  identity : String?
  reason : String?
  trace : String
  comparison : String
  trace_sha256 : String
  configuration_fields : Array[String]
}

///|
struct JobGroupReport {
  group : JobGroup
  zip_sha256 : String
  boards : Array[JobRow]
  plan : @scpi.Plan
}

///|
struct JobReport {
  work_order : String
  job_sha256 : String
  groups : Array[JobGroupReport]
  mut history_sha256 : String?
}

///|
fn raw_identification(trace : @scpi.Trace) -> String? {
  guard trace.exchanges.get(0) is Some(first) else { return None }
  let response = @scpi.decode(first.request.mode, first.bytes[:]) catch {
    _ => return None
  }
  if response is Line(text) {
    Some(text)
  } else {
    None
  }
}

///|
fn assess_job_board(
  expected : InstrumentVersion,
  trace : @scpi.Trace,
  comparison : JobComparison,
) -> (Int32, String, String?) {
  let identity = raw_identification(trace)
  if identity is Some(_) {
    check_instrument(parse_instrument_version(identity, "*IDN?"), expected) catch {
      GatePolicyError(message) => return (1, "identity_mismatch", Some(message))
    }
  }
  if comparison.reason
    is Some("configuration_changed" | "configuration_mismatch" as reason) {
    let details = reason + ": " + comparison.configuration_fields.join(", ")
    return (1, reason, Some(trace.failure.unwrap_or(details)))
  }
  if trace.failure is Some(message) {
    if message.contains("TimeoutError") {
      return (1, "timeout", Some(message))
    }
    if message.contains("connection closed after ") &&
      message.contains("[stage=read, received_bytes=") {
      return (1, "disconnected", Some(message))
    }
  }
  match comparison.status {
    0 => (0, "passed", None)
    2 => (2, "regression", Some("reading exceeds tolerance or verdict changed"))
    _ =>
      (
        1,
        "incomparable",
        if trace.failure is Some(_) {
          trace.failure
        } else {
          comparison.reason
        },
      )
  }
}

///|
async fn derive_job_report(
  job : BenchJob,
  bytes : Bytes,
  read : JobReader,
) -> JobReport {
  let groups = []
  for group in job.groups {
    let comparisons : Map[String, JobComparison] = Map([])
    let zip = group.folder() + "/evidence.zip"
    let evidence = inspect_evidence_bytes(read(zip, MAX_EVIDENCE_BYTES), (
      file,
      report,
    ) => {
      guard report is Object(fields) &&
        fields.get("id") is Some(String(id)) &&
        fields.get("status") is Some(Number(status, repr=_)) else {
        raise UsageError("invalid group comparison: " + file)
      }
      comparisons[id.to_lower()] = {
        status: status.to_int(),
        file: "comparison/" + file,
        reason: match fields.get("reason") {
          Some(String(reason)) => Some(reason)
          _ => None
        },
        configuration_fields: match fields.get("configuration_fields") {
          Some(Array(names)) =>
            names.map(name => {
              guard name is String(text) else {
                raise UsageError("invalid configuration field")
              }
              text
            })
          _ => []
        },
      }
    }) catch {
      error =>
        raise UsageError(
          "cannot verify evidence ZIP for " +
          group.id +
          ": " +
          failure_message(error),
        )
    }
    ignore(validate_baseline(group, evidence))
    let reader : EvidenceReader = { files: evidence.files, visited: Map([]), }
    let current = reader.load_batch("current")
    guard current.batch_source == group.batch_source &&
      current.timeout_ms == job.timeout_ms &&
      evidence.files["baseline/plan.json"] ==
      evidence.files["current/plan.json"] else {
      raise UsageError(
        "archived plan, board list or timeout does not match work order: " +
        group.id,
      )
    }
    let rows = []
    for board in current.batch.boards {
      let (trace, _) = current.read_session(board)
      let comparison = comparisons[board.id.to_lower()]
      let (status, outcome, reason) = assess_job_board(
        group.approval.selector.instrument,
        trace,
        comparison,
      )
      let trace_path = "current/board-" + board.id + "/trace.json"
      rows.push({
        board: board.id,
        dut: group.duts[board.id],
        outcome,
        status,
        identity: raw_identification(trace),
        reason,
        trace: trace_path,
        comparison: comparison.file,
        trace_sha256: sha256(evidence.files[trace_path][:]),
        configuration_fields: comparison.configuration_fields,
      })
    }
    groups.push({
      group,
      zip_sha256: evidence.zip_sha256,
      boards: rows,
      plan: current.plan,
    })
  }
  {
    work_order: job.work_order,
    job_sha256: sha256(bytes[:]),
    groups,
    history_sha256: None,
  }
}

///|
fn JobGroupReport::zip(self : JobGroupReport) -> String {
  self.group.folder() + "/evidence.zip"
}

///|
fn JobReport::counts(self : JobReport) -> (Int32, Int32, Int32) {
  let mut passed = 0
  let mut regressions = 0
  let mut errors = 0
  for group in self.groups {
    for board in group.boards {
      match board.status {
        0 => passed += 1
        2 => regressions += 1
        _ => errors += 1
      }
    }
  }
  (passed, regressions, errors)
}

///|
fn JobReport::status(self : JobReport) -> Int32 {
  let (_, regressions, errors) = self.counts()
  if errors > 0 {
    1
  } else if regressions > 0 {
    2
  } else {
    0
  }
}

///|
fn JobRow::json(self : JobRow) -> Json {
  let fields = Map([
    ("board", Json(self.board)),
    ("serial", Json(self.dut.serial)),
    ("dut_firmware", Json(self.dut.firmware)),
    ("outcome", Json(self.outcome)),
    ("status", Json(self.status)),
    (
      "instrument_idn",
      self.identity.map(value => Json(value)).unwrap_or(Json::null()),
    ),
    ("reason", self.reason.map(value => Json(value)).unwrap_or(Json::null())),
    ("trace", Json(self.trace)),
    ("comparison", Json(self.comparison)),
  ])
  if !self.configuration_fields.is_empty() {
    fields["configuration_fields"] = Json::array(
      self.configuration_fields.map(name => Json(name)),
    )
  }
  Json::object(fields)
}

///|
fn JobGroupReport::json(self : JobGroupReport) -> Json {
  let approval = Map::from_array(
    self.group.approval.properties().map(pair => (pair.0, Json(pair.1))),
  )
  Json::object(
    Map([
      ("id", Json(self.group.id)),
      ("approval", Json::object(approval)),
      ("evidence", Json(self.zip())),
      ("evidence_sha256", Json(self.zip_sha256)),
      ("boards", Json::array(self.boards.map(JobRow::json))),
    ]),
  )
}

///|
fn JobReport::json(self : JobReport) -> Json {
  let (passed, regressions, errors) = self.counts()
  let fields = Map([
    ("format", Json("moonscpi-job-result-v1")),
    ("work_order", Json(self.work_order)),
    ("job_sha256", Json(self.job_sha256)),
    ("status", Json(self.status())),
    ("passed", Json(passed)),
    ("regressions", Json(regressions)),
    ("errors", Json(errors)),
    ("groups", Json::array(self.groups.map(JobGroupReport::json))),
  ])
  if self.history_sha256 is Some(digest) {
    fields["format"] = Json("moonscpi-job-result-v2")
    fields["attempts_sha256"] = Json(digest)
  }
  Json::object(fields)
}

///|
fn JobReport::csv(self : JobReport) -> String {
  let out = StringBuilder()
  out.write_string(
    "work_order,group,board,serial,dut_firmware,baseline,outcome,instrument_idn,reason,evidence,trace,comparison\n",
  )
  for group in self.groups {
    for board in group.boards {
      let cells = [
        self.work_order,
        group.group.id,
        board.board,
        board.dut.serial,
        board.dut.firmware,
        group.group.approval.id,
        board.outcome,
        board.identity.unwrap_or(""),
        board.reason.unwrap_or(""),
        group.zip(),
        board.trace,
        board.comparison,
      ]
      out.write_string(cells.map(@scpi.csv_text).join(","))
      out.write_char('\n')
    }
  }
  out.to_string()
}

///|
fn JobReport::html(self : JobReport) -> String {
  let out = StringBuilder()
  let header =
    #|<!doctype html>
    #|<html lang="en">
    #|<meta charset="utf-8">
    #|<meta name="viewport" content="width=device-width,initial-scale=1">
    #|<title>MoonSCPI work order</title>
    #|<style>
    #|body{font:16px system-ui,sans-serif;line-height:1.5;margin:2rem auto;padding:0 1rem;max-width:80rem;color:#172536}
    #|table{border-collapse:collapse;width:100%;font-size:.9rem}th,td{border-bottom:1px solid #c8d3dc;text-align:left;padding:.5rem;vertical-align:top}
    #|thead{background:#edf3f8}.scroll{overflow:auto}code{overflow-wrap:anywhere}a{color:#124f80}
    #|</style>
    #|<main>
  out.write_string(header)
  out.write_string(
    "\n<h1>Work order " + xml_escape(self.work_order) + "</h1>\n",
  )
  let (passed, regressions, errors) = self.counts()
  out.write_string(
    "<p>Passed " +
    passed.to_string() +
    " · Regressions " +
    regressions.to_string() +
    " · Errors " +
    errors.to_string() +
    "</p>\n",
  )
  for group in self.groups {
    let approved = group.group.approval
    let selector = approved.selector
    out.write_string(
      "<h2>" +
      xml_escape(group.group.id) +
      "</h2>\n<p>" +
      xml_escape(
        selector.board_model +
        " hardware " +
        selector.hardware_revision +
        " · " +
        selector.instrument.description(),
      ) +
      "</p>\n<p>Baseline <code>" +
      xml_escape(approved.id) +
      "</code> · <a href=\"" +
      xml_escape(group.zip()) +
      "\">Evidence ZIP</a></p>\n",
    )
    out.write_string(
      "<div class=\"scroll\"><table><thead><tr><th scope=\"col\">Board</th><th scope=\"col\">Serial</th>" +
      "<th scope=\"col\">DUT firmware</th><th scope=\"col\">Outcome</th><th scope=\"col\">Instrument ID</th>" +
      "<th scope=\"col\">Reason</th><th scope=\"col\">Archive paths</th></tr></thead><tbody>\n",
    )
    for board in group.boards {
      out.write_string(
        "<tr><th scope=\"row\">" + xml_escape(board.board) + "</th>",
      )
      for
        field in [
          board.dut.serial,
          board.dut.firmware,
          board.outcome,
          board.identity.unwrap_or(""),
          board.reason.unwrap_or(""),
        ] {
        out.write_string("<td>" + xml_escape(field) + "</td>")
      }
      out.write_string(
        "<td><code>" +
        xml_escape(board.trace) +
        "</code><br><code>" +
        xml_escape(board.comparison) +
        "</code></td></tr>\n",
      )
    }
    out.write_string("</tbody></table></div>\n")
  }
  out.write_string("</main>\n</html>\n")
  out.to_string()
}
