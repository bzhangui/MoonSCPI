///|
fn summarize(results : Array[BoardResult]) -> (Int32, Int32, Int32) {
  let mut failures = 0
  let mut errors = 0
  for result in results {
    match result.status {
      1 => errors += 1
      2 => failures += 1
      _ => ()
    }
  }
  let status = if errors > 0 { 1 } else if failures > 0 { 2 } else { 0 }
  (status, failures, errors)
}

///|
fn BoardResult::to_json(self : BoardResult) -> Json {
  Json::object(
    Map([
      ("id", Json(self.id)),
      ("archive", Json(self.archive)),
      (
        "identity",
        self.identity.map(value => Json(value)).unwrap_or(Json::null()),
      ),
      ("status", Json(self.status)),
      (
        "failure",
        self.failure.map(value => Json(value)).unwrap_or(Json::null()),
      ),
      ("readings", Json(self.readings)),
      ("out_of_range", Json(self.out_of_range)),
    ]),
  )
}

///|
fn batch_summary(
  name : String,
  results : Array[BoardResult],
  status : Int32,
  failures : Int32,
  errors : Int32,
  started : UInt64,
  timeout_ms : Int32,
  mode : String,
) -> Json {
  Json::object(
    Map([
      ("format", Json("moonscpi-batch-v1")),
      ("tool_version", Json(VERSION)),
      ("mode", Json(mode)),
      ("name", Json(name)),
      ("started_unix_ms", Json(started.to_double())),
      ("finished_unix_ms", Json(@env.now().to_double())),
      ("timeout_ms", Json(timeout_ms)),
      ("status", Json(status)),
      ("passed", Json(results.length() - failures - errors)),
      ("out_of_range", Json(failures)),
      ("errors", Json(errors)),
      ("boards", Json::array(results.map(BoardResult::to_json))),
      ("capture_bound", Json(results.iter().all(row => row.capture_bound))),
      (
        "session_sha256",
        Json::array(results.map(row => Json(row.session_digest))),
      ),
    ]),
  )
}

///|
fn xml_escape(text : String) -> String {
  let escaped = StringBuilder()
  for char in text {
    match char {
      '&' => escaped.write_string("&amp;")
      '<' => escaped.write_string("&lt;")
      '>' => escaped.write_string("&gt;")
      '"' => escaped.write_string("&quot;")
      '\'' => escaped.write_string("&apos;")
      '\n' => escaped.write_string("&#10;")
      '\r' => escaped.write_string("&#13;")
      '\t' => escaped.write_string("&#9;")
      _ => {
        let code = char.to_int()
        if code >= 0x20 && code != 0xfffe && code != 0xffff {
          escaped.write_char(char)
        } else {
          escaped.write_char('\u{fffd}')
        }
      }
    }
  }
  escaped.to_string()
}

///|
enum JUnitIssue {
  TestFailure(String, String, String)
  TestError(String, String, String)
}

///|
struct JUnitCase {
  name : String
  issue : JUnitIssue?
  output : String?
}

///|
fn junit_counts(cases : Array[JUnitCase]) -> (Int32, Int32) {
  let mut failures = 0
  let mut errors = 0
  for item in cases {
    match item.issue {
      Some(TestError(_, _, _)) => errors += 1
      Some(TestFailure(_, _, _)) => failures += 1
      None => ()
    }
  }
  (failures, errors)
}

///|
fn junit_suite(
  name : String,
  cases : Array[JUnitCase],
  properties~ : Array[(String, String)] = [],
) -> String {
  let (failures, errors) = junit_counts(cases)
  let xml = StringBuilder()
  xml.write_string("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n")
  xml.write_string(
    "<testsuite name=\"" +
    xml_escape(name) +
    "\" tests=\"" +
    cases.length().to_string() +
    "\" failures=\"" +
    failures.to_string() +
    "\" errors=\"" +
    errors.to_string() +
    "\">\n",
  )
  if !properties.is_empty() {
    xml.write_string("  <properties>\n")
    for property in properties {
      let (key, value) = property
      xml.write_string(
        "    <property name=\"" +
        xml_escape(key) +
        "\" value=\"" +
        xml_escape(value) +
        "\" />\n",
      )
    }
    xml.write_string("  </properties>\n")
  }
  for item in cases {
    xml.write_string(
      "  <testcase classname=\"MoonSCPI\" name=\"" +
      xml_escape(item.name) +
      "\">\n",
    )
    if item.issue is Some(problem) {
      let (element, kind, message, details) = match problem {
        TestFailure(kind, message, details) =>
          ("failure", kind, message, details)
        TestError(kind, message, details) => ("error", kind, message, details)
      }
      xml.write_string(
        "    <" +
        element +
        " type=\"" +
        xml_escape(kind) +
        "\" message=\"" +
        xml_escape(message) +
        "\">" +
        xml_escape(details) +
        "</" +
        element +
        ">\n",
      )
    }
    if item.output is Some(output) {
      xml.write_string(
        "    <system-out>" + xml_escape(output) + "</system-out>\n",
      )
    }
    xml.write_string("  </testcase>\n")
  }
  xml.write_string("</testsuite>\n")
  xml.to_string()
}

///|
fn junit_report(name : String, results : Array[BoardResult]) -> String {
  let cases = results.map(result => {
    let issue = match result.status {
      1 =>
        Some(
          TestError(
            "measurement",
            "measurement failed",
            result.failure.unwrap_or("instrument error"),
          ),
        )
      2 =>
        Some(
          TestFailure(
            "threshold",
            "measurement outside limits",
            result.out_of_range.to_string() + " reading(s) outside limits",
          ),
        )
      _ => None
    }
    { name: result.id, issue, output: Some(result.archive + "/report.json"), }
  })
  junit_suite(name, cases)
}
