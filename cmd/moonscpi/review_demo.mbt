///|
const DEMO_FORMAT = "moonscpi-review-demo-v2"

///|
const LEGACY_DEMO_FORMAT = "moonscpi-review-demo-v1"

///|
const DEMO_TIMEOUT = 1500

///|
const DEMO_POWER =
  #|{"name":"5 V supply","expected_idn_prefix":"MoonSCPI,SimPSU,","steps":[{"kind":"scalar","name":"voltage","query":":MEAS:VOLT?","unit":"V","min":4.9,"max":5.1},{"kind":"scalar","name":"current","query":":MEAS:CURR?","unit":"A","min":0,"max":0.5}]}

///|
const DEMO_DMM =
  #|{"name":"Meter repeatability","expected_idn_prefix":"MoonSCPI,SimDMM,","steps":[{"kind":"scalar","name":"voltage","query":"READ?","unit":"V","samples":3,"min":4.95,"max":5.05}]}

///|
const DEMO_SCOPE =
  #|{"name":"Five waveform samples","expected_idn_prefix":"MoonSCPI,SimScope,","steps":[{"kind":"waveform","name":"channel_1","preamble":":WAV:PRE?","query":":WAV:DATA?","encoding":"u8","terminator":"lf","unit":"V","min":-2,"max":2}]}

///|
struct DemoScenario {
  id : String
  profile : SimInstrument
  fault : SimFault
  drift : Double
  plan : String
  status : Int32
  responses : Int32
  values : Array[Double]
  failure_contains : String?
}

///|
fn demo_scenarios() -> Array[DemoScenario] {
  let power : DemoScenario = {
    id: "power",
    profile: SimPower,
    fault: SimNormal,
    drift: 0.0,
    plan: DEMO_POWER,
    status: 0,
    responses: 3,
    values: [4.98, 0.25],
    failure_contains: None,
  }
  let dmm : DemoScenario = {
    ..power,
    id: "dmm",
    profile: SimDmm,
    plan: DEMO_DMM,
    responses: 4,
    values: [5.001, 4.999, 5.0],
  }
  let scope : DemoScenario = {
    ..power,
    id: "scope",
    profile: SimScope,
    plan: DEMO_SCOPE,
    values: [-0.25, 0.25, 0.85, -0.45, -0.15],
  }
  [
    power,
    dmm,
    scope,
    {
      ..power,
      id: "power-drift",
      drift: 0.25,
      status: 2,
      values: [5.23, 0.25],
    },
    {
      ..power,
      id: "wrong-instrument",
      fault: SimIdentityMismatch,
      status: 1,
      responses: 1,
      values: [],
      failure_contains: Some("identification does not match"),
    },
    {
      ..power,
      id: "timeout",
      fault: SimTimeout,
      status: 1,
      responses: 1,
      values: [],
      failure_contains: Some("TimeoutError"),
    },
    {
      ..scope,
      id: "scope-truncated",
      fault: SimTruncated,
      status: 1,
      responses: 2,
      values: [],
      failure_contains: Some("connection closed"),
    },
  ]
}

///|
async fn capture_demo(folder : String, scenario : DemoScenario) -> Unit {
  let archive = open_archive(folder + "/" + scenario.id, scenario.plan)
  defer archive.directory.close()
  let plan = @scpi.Plan::parse(scenario.plan[:])
  let simulator : Simulator = {
    profile: scenario.profile,
    fault: scenario.fault,
    drift: scenario.drift,
    port: 0,
    sessions: 1,
  }
  let host = "127.0.0.1"
  let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer server.close()
  let trace = @aio.with_task_group(group => {
    group.spawn_bg(() => {
      let (stream, _) = @aio.with_timeout(DEMO_TIMEOUT, () => server.accept())
      defer stream.close()
      simulator.serve(stream)
    })
    @runner.capture(
      plan,
      host,
      port=server.addr.port(),
      timeout_ms=DEMO_TIMEOUT,
    )
  })
  ignore(
    archive.finish(
      trace,
      plan.evaluate(trace),
      plan.requests().length(),
      DEMO_TIMEOUT,
    ),
  )
}

///|
async fn demo_case_report(
  read : JobReader,
  scenario : DemoScenario,
  version : String,
) -> (Json, @scpi.Report) {
  let prefix = scenario.id + "/"
  let plan = @scpi.Plan::parse(scenario.plan[:])
  let trace = @scpi.Trace::parse(
    @utf8.decode(read(prefix + "trace.json", 65536)[:])[:],
  )
  let report = if legacy_rounding(version) && version != "0.29.2" {
    plan.evaluate_original_archive(trace)
  } else if version == "0.29.2" {
    plan.evaluate_legacy_archive(trace)
  } else if version == "0.29.3" {
    plan.evaluate_v293_archive(trace)
  } else {
    plan.evaluate(trace)
  }
  guard report.status() == scenario.status &&
    trace.exchanges.length() == scenario.responses &&
    report.readings.length() == scenario.values.length() else {
    raise UsageError("unexpected outcome in demo case " + scenario.id)
  }
  for index, value in scenario.values {
    guard (report.readings[index].value - value).abs() <= 1.0e-9 else {
      raise UsageError("unexpected reading in demo case " + scenario.id)
    }
  }
  if scenario.failure_contains is Some(expected) {
    guard report.failure is Some(failure) && failure.contains(expected) else {
      raise UsageError("unexpected diagnostic in demo case " + scenario.id)
    }
  }
  verify_job_artifact(
    read,
    prefix + "plan.json",
    @utf8.encode(scenario.plan[:]),
    subject="demo",
  )
  verify_job_artifact(
    read,
    prefix + "report.json",
    json_bytes(report.to_json()),
    subject="demo",
  )
  verify_job_artifact(
    read,
    prefix + "report.csv",
    @utf8.encode(report.to_csv()[:]),
    subject="demo",
  )
  let session = parse_marker(
    @utf8.decode(read(prefix + "session.json", 65536)[:]),
    prefix + "session.json",
    "moonscpi-session-v1",
  )
  verify_session(
    session,
    prefix + "session.json",
    report,
    version~,
    mode="capture",
    planned=plan.requests().length(),
    recorded=trace.exchanges.length(),
    timeout_ms=DEMO_TIMEOUT,
  )
  let row = Json::object(
    Map([
      ("id", Json(scenario.id)),
      ("expected_exit", Json(scenario.status)),
      ("actual_exit", Json(report.status())),
      ("readings", Json(report.readings.length())),
      ("trace", Json(prefix + "trace.json")),
    ]),
  )
  (row, report)
}

///|
async fn demo_report(
  read : JobReader,
  version : String,
  format : String,
) -> (Json, String, String) {
  let results = []
  let rows = []
  let cases = []
  for scenario in demo_scenarios() {
    let (row, report) = demo_case_report(read, scenario, version)
    rows.push(row)
    results.push((scenario, report))
    cases.push({
      name: scenario.id,
      issue: None,
      output: Some(scenario.id + "/report.json"),
    })
  }
  let summary = Json::object(
    Map([
      ("format", Json(format)),
      ("tool_version", Json(version)),
      ("passed", Json(rows.length())),
      ("cases", Json::array(rows)),
    ]),
  )
  (
    summary,
    junit_suite("MoonSCPI native reviewer demo", cases),
    demo_html(version, results),
  )
}

///|
async fn reviewer_demo(folder : String) -> Int32 {
  let directory = new_output_directory(folder)
  defer directory.close()
  for scenario in demo_scenarios() {
    capture_demo(folder, scenario)
  }
  let files = Map([])
  let read = job_reader(folder)
  let (report, junit, html) = demo_report(
    (name, limit) => {
      let bytes = read(name, limit)
      files[name] = bytes
      bytes
    },
    VERSION,
    DEMO_FORMAT,
  )
  let summary_bytes = json_bytes(report)
  let junit_bytes = @utf8.encode(junit[:])
  write_file_atomically(folder + "/summary.json", summary_bytes)
  write_file_atomically(folder + "/junit.xml", junit_bytes)
  files["summary.json"] = summary_bytes
  files["junit.xml"] = junit_bytes
  let page = @utf8.encode(html[:])
  write_file_atomically(folder + "/index.html", page)
  files["index.html"] = page
  let records = []
  for path, bytes in files {
    records.push({ path, size: bytes.length(), digest: sha256(bytes[:]), })
  }
  let manifest : EvidenceManifest = { tool_version: VERSION, files: records, }
  publish_manifest(
    directory,
    folder,
    "manifest.json",
    manifest.to_json(format=DEMO_FORMAT),
  )
  line(report.stringify())
  0
}

///|
async fn verify_reviewer_demo(folder : String) -> Int32 {
  let read = job_reader(folder)
  let marker = read("manifest.json", 131072)
  let text = @utf8.decode(marker[:])
  let format = match @json.parse(text[:], reject_duplicate_keys=true) {
    { "format": String(name), .. } if name == LEGACY_DEMO_FORMAT =>
      LEGACY_DEMO_FORMAT
    _ => DEMO_FORMAT
  }
  let manifest = EvidenceManifest::parse(text, format~)
  let files = Map([("manifest.json", marker)])
  let capture : JobReader = (name, limit) => {
    let bytes = read(name, limit)
    files[name] = bytes
    bytes
  }
  let (report, junit, html) = demo_report(
    capture,
    manifest.tool_version,
    format,
  )
  if format == DEMO_FORMAT {
    verify_job_artifact(
      capture,
      "index.html",
      @utf8.encode(html[:]),
      subject="demo",
    )
  }
  verify_job_artifact(
    capture,
    "summary.json",
    json_bytes(report),
    subject="demo",
  )
  verify_job_artifact(
    capture,
    "junit.xml",
    @utf8.encode(junit[:]),
    subject="demo",
  )
  manifest.verify(files)
  line(report.stringify())
  0
}
