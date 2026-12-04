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
fn junit_report(
  name : String,
  results : Array[BoardResult],
  failures : Int32,
  errors : Int32,
) -> String {
  let xml = StringBuilder()
  xml.write_string("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n")
  xml.write_string(
    "<testsuite name=\"" +
    xml_escape(name) +
    "\" tests=\"" +
    results.length().to_string() +
    "\" failures=\"" +
    failures.to_string() +
    "\" errors=\"" +
    errors.to_string() +
    "\">\n",
  )
  for result in results {
    xml.write_string(
      "  <testcase classname=\"MoonSCPI\" name=\"" +
      xml_escape(result.id) +
      "\">\n",
    )
    match result.status {
      1 =>
        xml.write_string(
          "    <error type=\"measurement\" message=\"measurement failed\">" +
          xml_escape(result.failure.unwrap_or("instrument error")) +
          "</error>\n",
        )
      2 =>
        xml.write_string(
          "    <failure type=\"threshold\" message=\"measurement outside limits\">" +
          result.out_of_range.to_string() +
          " reading(s) outside limits</failure>\n",
        )
      _ => ()
    }
    xml.write_string(
      "    <system-out>" +
      xml_escape(result.archive) +
      "/report.json</system-out>\n",
    )
    xml.write_string("  </testcase>\n")
  }
  xml.write_string("</testsuite>\n")
  xml.to_string()
}
