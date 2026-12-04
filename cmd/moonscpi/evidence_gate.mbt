///|
suberror GatePolicyError {
  GatePolicyError(String)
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
    Some(TestError("incomparable", reason, location + failure))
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
  expected : String,
  report_path : String,
) -> Int32 {
  guard !report_path.trim().is_empty() && !@fs.exists(report_path[:]) else {
    raise UsageError("expected a new JUnit report path: " + report_path)
  }
  let reports = []
  let (pin, cases) = try {
    let approved = expected.to_lower()
    guard valid_sha256(approved) else {
      raise GatePolicyError("expected a 64-digit SHA-256 baseline fingerprint")
    }
    let evidence = inspect_evidence(path, (file, report) => {
      reports.push(board_comparison_case(file, report))
    })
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
    (Some(actual), reports)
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
      )
    }
  }
  let (failures, errors) = junit_counts(cases)
  let status = if errors > 0 { 1 } else if failures > 0 { 2 } else { 0 }
  let xml = junit_suite("MoonSCPI regression gate", cases)
  write_file_atomically(report_path, @utf8.encode(xml[:]))
  let result = Json::object(
    Map([
      ("format", Json("moonscpi-gate-v1")),
      ("baseline_sha256", pin.map(value => Json(value)).unwrap_or(Json::null())),
      ("status", Json(status)),
      ("passed", Json(cases.length() - failures - errors)),
      ("regressions", Json(failures)),
      ("errors", Json(errors)),
    ]),
  )
  line(result.stringify())
  status
}
