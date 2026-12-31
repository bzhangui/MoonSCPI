///|
suberror GatePolicyError {
  GatePolicyError(String)
}

///|
enum GateApproval {
  Pinned(String)
  Catalog(CatalogRequest)
}

///|
fn comparison_identity(report : Json, side : String) -> String? {
  if report is Object(fields) &&
    fields.get(side) is Some(Object(board)) &&
    board.get("identity") is Some(String(idn)) {
    Some(idn)
  } else {
    None
  }
}

///|
fn board_comparison_case(
  file : String,
  report : Json,
) -> JUnitCase raise UsageError {
  guard report is Object(fields) &&
    fields.get("id") is Some(String(name)) &&
    fields.get("status") is Some(Number(state, repr=_)) else {
    raise UsageError("invalid recomputed board report: " + file)
  }
  let location = "comparison/" + file
  let issue = if state == 1.0 {
    let reason = match fields.get("reason") {
      Some(String(value)) => value
      _ => "comparison could not be completed"
    }
    let failure = match fields.get("current") {
      Some(Object(current)) =>
        match current.get("failure") {
          Some(String(value)) => "\n" + value
          _ => ""
        }
      _ => ""
    }
    let configuration = match fields.get("configuration_fields") {
      Some(Array(names)) =>
        "\nconfiguration fields: " +
        names
        .map(value => {
          if value is String(name) {
            name
          } else {
            value.stringify()
          }
        })
        .join(", ")
      _ => ""
    }
    Some(TestError("incomparable", reason, location + configuration + failure))
  } else if fields.get("baseline") is Some(Object(baseline)) &&
    baseline.get("status") is Some(Number(status, repr=_)) &&
    status != 0.0 {
    Some(TestError("baseline", "approved baseline must pass", location))
  } else if state == 2.0 {
    Some(
      TestFailure(
        "regression", "readings outside tolerance or verdict changed", location,
      ),
    )
  } else {
    None
  }
  { name, issue, output: Some(location), }
}

///|
async fn gate_evidence(
  path : String,
  approval : GateApproval,
  report_path : String,
) -> Int32 {
  guard !report_path.trim().is_empty() && !@fs.exists(report_path[:]) else {
    raise UsageError("expected a new JUnit report path: " + report_path)
  }
  let (pin, cases, selection) = try {
    let approval = match approval {
      Pinned(expected) => {
        let expected = expected.to_lower()
        guard valid_sha256(expected) else {
          raise GatePolicyError(
            "expected a 64-digit SHA-256 baseline fingerprint",
          )
        }
        Pinned(expected)
      }
      Catalog(_) => approval
    }
    let reports = []
    let boards = []
    let evidence = inspect_evidence(path, (file, report) => {
      reports.push(board_comparison_case(file, report))
      if approval is Catalog(_) {
        boards.push({
          file: "comparison/" + file,
          baseline: comparison_identity(report, "baseline"),
          current: comparison_identity(report, "current"),
        })
      }
    })
    let (approved, selected) = match approval {
      Pinned(expected) => (expected, None)
      Catalog(request) => {
        let entry = request.select(boards)
        (entry.sha256, Some(entry))
      }
    }
    let actual = evidence.manifest.baseline_sha256()
    guard actual == approved else {
      raise GatePolicyError(
        "baseline or tolerance fingerprint mismatch: expected " +
        approved +
        ", observed " +
        actual,
      )
    }
    guard evidence.files["baseline/plan.json"] ==
      evidence.files["current/plan.json"] else {
      raise GatePolicyError(
        "current/plan.json does not match the approved baseline plan",
      )
    }
    if evidence.unbound_candidate && evidence.diff_status == 0 {
      raise GatePolicyError(
        "independent multi-board pass requires board-bound capture evidence",
      )
    }
    (Some(actual), reports, selected)
  } catch {
    GatePolicyError(message) => {
      diagnostic(message)
      (
        None,
        [
          {
            name: "baseline-policy",
            issue: Some(
              TestError("policy", "baseline policy rejected", message),
            ),
            output: None,
          },
        ],
        None,
      )
    }
    error => {
      let message = failure_message(error)
      diagnostic(message)
      (
        None,
        [
          {
            name: "evidence",
            issue: Some(
              TestError("evidence", "evidence verification failed", message),
            ),
            output: None,
          },
        ],
        None,
      )
    }
  }
  let (failures, errors) = junit_counts(cases)
  let status = if errors > 0 { 1 } else if failures > 0 { 2 } else { 0 }
  let properties = selection.map(ApprovedBaseline::properties).unwrap_or([])
  let xml = junit_suite("MoonSCPI regression gate", cases, properties~)
  write_file_atomically(report_path, @utf8.encode(xml[:]))
  let result = Map([
    ("format", Json("moonscpi-gate-v1")),
    ("baseline_sha256", pin.map(value => Json(value)).unwrap_or(Json::null())),
    ("status", Json(status)),
    ("passed", Json(cases.length() - failures - errors)),
    ("regressions", Json(failures)),
    ("errors", Json(errors)),
  ])
  if approval is Catalog(_) {
    result["catalog_entry"] = match selection {
      Some(_) =>
        Json::object(
          Map::from_array(properties.map(pair => (pair.0, Json(pair.1)))),
        )
      None => Json::null()
    }
  }
  line(Json::object(result).stringify())
  status
}
