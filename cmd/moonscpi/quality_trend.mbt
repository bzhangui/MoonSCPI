///|
fn counts_json(counts : Map[String, Int32]) -> Json {
  let fields = Map([])
  for key, count in counts {
    fields[key] = Json(count)
  }
  Json::object(fields)
}

///|
fn rate(count : Int32, total : Int32) -> Json {
  if total == 0 {
    Json::null()
  } else {
    Json(count.to_double() / total.to_double())
  }
}

///|
fn matrix_method(run : MatrixRun) -> Json raise {
  guard @json.parse(@utf8.decode(run.source[:], ignore_bom=true)[:])
    is Object(fields) else {
    raise UsageError("invalid matrix")
  }
  let board = run.plan.points[0].board
  guard board.model != "" &&
    run.plan.points
    .iter()
    .all(p => p.board.model == board.model && p.board.revision == board.revision) else {
    raise UsageError(
      "trend requires a single declared model and revision per lot",
    )
  }
  Json::array([
    Json(board.model),
    Json(board.revision),
    fields["rounds"],
    fields["conditions"],
  ])
}

///|
async fn matrix_trend(
  folder : String,
  pin : String,
  args : ArrayView[String],
) -> Int32 {
  let strict = args.get(0) == Some("--strict")
  let paths = if strict { args[1:] } else { args }
  guard paths.length() >= 2 && paths.length() <= 32 && valid_sha256(pin) else {
    raise UsageError(
      "expected approved SHA256 and 2..32 chronological matrix ZIPs",
    )
  }
  let lots = []
  let seen = Map([])
  let medians : Map[(String, String), Double] = Map([])
  let references : Map[String, @scpi.BenchReport] = Map([])
  let mut signature_base = Json::null()
  let mut status = 0
  let mut initial_yield = 0.0
  let html = StringBuilder()
  html.write_string(
    "<!doctype html><meta charset=utf-8><title>MoonSCPI quality</title><style>body{font:16px system-ui;margin:3em;color:#163347}td,th{padding:.45em;border-bottom:1px solid #ccd}meter{width:12em} .s2{color:#b42213}.s1{color:#885900}code{overflow-wrap:anywhere}</style><h1>MoonSCPI · Batch quality</h1>",
  )
  let csv = StringBuilder()
  csv.write_string(
    "lot,point,first,final,intermittent,history,efficiency_pct,sha256\n",
  )
  let cases = []
  for index, path in paths {
    let data = read_bytes(path, MAX_EVIDENCE_BYTES)
    let digest = sha256(data[:])
    guard !seen.contains(digest) else {
      raise UsageError("duplicate batch evidence")
    }
    seen[digest] = true
    if index == 0 && digest != pin {
      raise UsageError("unapproved matrix baseline")
    }
    let run = matrix_read(data)
    let signature = matrix_method(run)
    let summary = run.plan.summarize(run.reports())
    if index == 0 {
      guard summary.status == 0 else { raise UsageError("baseline must pass") }
      signature_base = signature
    }
    guard signature_base == signature else {
      raise UsageError("incomparable model, revision, conditions or method")
    }
    let mut verdict = summary.status
    let mut first_pass = 0
    let mut recovered = 0
    let mut first_fail = 0
    let mut intermittent = 0
    let mut longest = 0
    let mut retests = 0
    let anomalies = Map([])
    let conditions = Map([])
    let rows = []
    let loads : Map[(String, String), (@scpi.BenchReport, @scpi.BenchReport)] = Map([],
    )
    let table = StringBuilder()
    let groups : Map[(String, String), Array[Double]] = Map([])
    for i, point in run.plan.points {
      let history = run.history[i]
      let sequence = history.map(p => p.report.status)
      let quality = @scpi.analyze_attempts(sequence)
      let first = sequence.get(0).unwrap_or(1)
      let final_status = sequence.last().unwrap_or(1)
      if first == 0 {
        first_pass += 1
      }
      if first == 2 {
        first_fail += 1
      }
      if history.length() > 1 {
        retests += 1
      }
      if quality.recovered {
        recovered += 1
      }
      if quality.intermittent {
        intermittent += 1
      }
      if quality.longest_failure > longest {
        longest = quality.longest_failure
      }
      if sequence.contains(2) || sequence.contains(1) || sequence.is_empty() {
        anomalies[point.board.id] = anomalies.get(point.board.id).unwrap_or(0) +
          1
        conditions[point.condition] = conditions
          .get(point.condition)
          .unwrap_or(0) +
          1
      }
      let mut result = final_status
      let mut efficiency = Json::null()
      if history.last() is Some(current) {
        if references.get(point.condition) is Some(base) {
          let (comparison, _) = point.plan.compare(base, current.report)
          if comparison == 1 {
            result = 1
          }
        } else if index == 0 {
          references[point.condition] = current.report
        }
        if current.report.efficiency() is Some(value) {
          efficiency = Json(value)
        }
        if current.report.reading("load", "current", "A") is Some(amps) {
          let key = (point.board.id, point.condition)
          let (light, heavy) = loads
            .get(key)
            .unwrap_or((current.report, current.report))
          loads[key] = (
            if amps < light.reading("load", "current", "A").unwrap() {
              current.report
            } else {
              light
            },
            if amps > heavy.reading("load", "current", "A").unwrap() {
              current.report
            } else {
              heavy
            },
          )
        }
        if current.report.status != 1 {
          for metric in current.report.measurements {
            if metric.value_mv is Some(value) {
              let key = (point.condition, metric.name)
              if !groups.contains(key) {
                groups[key] = []
              }
              groups[key].push(value)
            }
          }
        }
      }
      if strict && sequence.contains(2) {
        result = combine_verdict(result, 2)
      }
      verdict = combine_verdict(verdict, result)
      let timeline = sequence.map(s => s.to_string()).join(" -> ")
      let label = point.label()
      let hashes = history.map(p => p.digest)
      rows.push(
        Json::object(
          Map([
            ("point", Json(label)),
            ("attempts", Json::array(hashes.map(v => Json(v)))),
            ("timeline", Json(timeline)),
            ("intermittent", Json(quality.intermittent)),
            ("status", Json(result)),
            ("efficiency_pct", efficiency),
          ]),
        ),
      )
      csv.write_string(
        [
          index.to_string(),
          label,
          first.to_string(),
          final_status.to_string(),
          quality.intermittent.to_string(),
          timeline,
          matrix_csv_field(efficiency),
          hashes.last().unwrap_or(""),
        ].join(",") +
        "\n",
      )
      table.write_string(
        "<tr class=s" +
        result.to_string() +
        "><td>" +
        xml_escape(label) +
        "</td><td>" +
        timeline +
        "</td><td>" +
        result.to_string() +
        "</td><td>" +
        efficiency.stringify() +
        "</td><td><details><summary>SHA-256</summary><code>" +
        hashes.join("<br>") +
        "</code></details></td></tr>",
      )
    }
    if index == 0 && verdict != 0 {
      raise UsageError("baseline configuration or history rejected")
    }
    let total = run.plan.points.length()
    let fpy = first_pass.to_double() / total.to_double()
    if index == 0 {
      initial_yield = fpy
    }
    let mut warning = fpy < initial_yield
    let metrics = []
    html.write_string(
      "<h2>" +
      xml_escape(run.plan.name) +
      "</h2><code>" +
      digest +
      "</code><p>First pass <meter min=0 max=" +
      total.to_string() +
      " value=" +
      first_pass.to_string() +
      "></meter> " +
      first_pass.to_string() +
      "/" +
      total.to_string() +
      " · Final " +
      summary.passed.to_string() +
      " · Intermittent " +
      intermittent.to_string() +
      "</p>",
    )
    for key, values in groups {
      values.sort_by((a, b) => a.compare(b))
      let n = values.length()
      let median = values[(n - 1) / 2] / 2.0 + values[n / 2] / 2.0
      if index == 0 {
        medians[key] = median
      }
      let delta = median - medians[key]
      if delta > 0.0 {
        warning = true
      }
      metrics.push(
        Json::object(
          Map([
            ("condition", Json(key.0)),
            ("metric", Json(key.1)),
            ("median_mv", Json(median)),
            ("delta_mv", Json(delta)),
          ]),
        ),
      )
      html.write_string(
        "<p>" +
        xml_escape(key.0 + " / " + key.1) +
        " <meter min=0 max=100 value=" +
        median.to_string() +
        "></meter> " +
        median.to_string() +
        " mV</p>",
      )
    }
    let regulation = []
    for key, pair in loads {
      if pair.0.load_regulation(pair.1) is Some(value) {
        regulation.push(
          Json::object(
            Map([
              ("board", Json(key.0)),
              ("condition", Json(key.1)),
              ("percent", Json(value)),
            ]),
          ),
        )
        html.write_string(
          "<p>" +
          key.0 +
          " / " +
          key.1 +
          " load regulation " +
          value.to_string() +
          "%</p>",
        )
      }
    }
    let ranking = anomalies.keys().to_array()
    ranking.sort_by((a, b) => anomalies[b].compare(anomalies[a]))
    html.write_string(
      "<p>Board exceptions: " +
      ranking.map(b => b + " (" + anomalies[b].to_string() + ")").join(", ") +
      "</p><table><tr><th>Point</th><th>Attempts</th><th>Gate</th><th>Efficiency %</th><th>Evidence</th></tr>" +
      table.to_string() +
      "</table>",
    )
    let lot = Json::object(
      Map([
        ("name", Json(run.plan.name)),
        ("sha256", Json(digest)),
        ("status", Json(verdict)),
        ("warning", Json(warning)),
        ("load_regulation", Json::array(regulation)),
        ("first_pass_rate", Json(fpy)),
        ("final_pass_rate", rate(summary.passed, total)),
        ("recovery_rate", rate(recovered, first_fail)),
        ("intermittent_rate", rate(intermittent, total)),
        ("retested", Json(retests)),
        ("longest_failure", Json(longest)),
        ("condition_exceptions", counts_json(conditions)),
        ("board_exceptions", counts_json(anomalies)),
        ("metrics", Json::array(metrics)),
        ("points", Json::array(rows)),
      ]),
    )
    lots.push(lot)
    cases.push({
      name: run.plan.name,
      issue: matrix_issue(verdict, digest),
      output: None,
    })
    status = combine_verdict(status, verdict)
  }
  let report = Json::object(
    Map([
      ("status", Json(status)),
      ("strict", Json(strict)),
      ("lots", Json::array(lots)),
    ]),
  )
  let dir = new_output_directory(folder)
  defer dir.close()
  write_artifact(dir, "report.json", report.stringify())
  write_artifact(dir, "report.html", html.to_string())
  write_artifact(dir, "points.csv", csv.to_string())
  write_artifact(dir, "junit.xml", junit_suite("Batch quality", cases))
  line(Json(status).stringify())
  status
}
