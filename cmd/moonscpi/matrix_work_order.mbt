///|
const MATRIX_EVIDENCE_FORMAT = "moonscpi-matrix-evidence-v1"

///|
const MAX_MATRIX_ATTEMPTS = 4

///|
struct MatrixRun {
  plan : @scpi.MatrixPlan
  source : Bytes
  layout : Bytes
  history : Array[Array[BenchProof]]
}

///|
fn load_matrix(source : Bytes, layout : Bytes) -> MatrixRun raise {
  let plan = @scpi.MatrixPlan::parse(
    @utf8.decode(source[:], ignore_bom=true)[:],
  )
  let text = @utf8.decode(layout[:], ignore_bom=true)
  for point in plan.points {
    ignore(point.plan.bind(text[:]))
  }
  { plan, source, layout, history: plan.points.map(_ => []), }
}

///|
fn matrix_member(point : Int32, attempt : Int32) -> String {
  "attempts/" + (point + 1).to_string() + "-" + attempt.to_string() + ".zip"
}

///|
fn MatrixRun::accept(
  self : MatrixRun,
  index : Int32,
  data : Bytes,
) -> Unit raise {
  let proof = bench_read_proof(data)
  let attempts = self.history[index]
  let point = self.plan.points[index]
  guard proof.source == @utf8.encode(point.source[:]) &&
    proof.layout == self.layout &&
    proof.number == attempts.length() + 1 &&
    proof.parent == attempts.last().map(parent => parent.digest) else {
    raise UsageError("inconsistent attempt history for " + point.label())
  }
  attempts.push(proof)
}

///|
fn MatrixRun::reports(self : MatrixRun) -> Array[@scpi.BenchReport?] {
  self.history.map(attempts => attempts.last().map(proof => proof.report))
}

///|
fn MatrixRun::report(self : MatrixRun) -> Json raise {
  let summary = self.plan.summarize(self.reports())
  let rows = self.plan.points.mapi((index, point) => {
    let attempts = self.history[index]
    Json::object(
      Map([
        ("board", Json(point.board.id)),
        ("revision", Json(point.board.revision)),
        ("condition", Json(point.condition)),
        ("round", Json(point.round)),
        ("attempts", Json::array(attempts.map(proof => Json(proof.digest)))),
        (
          "selected",
          attempts.last().map(proof => proof.json()).unwrap_or(Json::null()),
        ),
      ]),
    )
  })
  Json::object(
    Map([
      ("format", Json("moonscpi-matrix-result-v1")),
      ("name", Json(self.plan.name)),
      ("status", Json(summary.status)),
      ("passed", Json(summary.passed)),
      ("failed", Json(summary.failed)),
      ("blocked", Json(summary.blocked)),
      ("missing", Json(summary.missing)),
      ("points", Json::array(rows)),
      ("statistics", Json::array(summary.statistics)),
    ]),
  )
}

///|
fn matrix_csv_field(value : Json) -> String {
  match value {
    Null => ""
    String(text) => "\"" + text.replace_all(old="\"", new="\"\"") + "\""
    _ => value.stringify()
  }
}

///|
fn MatrixRun::csv(self : MatrixRun) -> Bytes raise {
  let columns = [
    "board", "revision", "condition", "metric", "samples", "median_mv", "max_mv",
    "spread_mv",
  ]
  let out = StringBuilder()
  out.write_string(columns.join(",") + "\n")
  for row in self.plan.summarize(self.reports()).statistics {
    if row is Object(fields) {
      out.write_string(
        columns.map(key => matrix_csv_field(fields[key])).join(",") + "\n",
      )
    }
  }
  @utf8.encode(out.to_string()[:])
}

///|
fn matrix_issue(status : Int32, detail : String) -> JUnitIssue? {
  match status {
    0 => None
    2 =>
      Some(TestFailure("regression", "matrix measurement regression", detail))
    _ => Some(TestError("incomplete", "matrix point is not comparable", detail))
  }
}

///|
fn MatrixRun::junit(self : MatrixRun) -> Bytes {
  let rows = self.plan.points.mapi((index, point) => {
    let report = self.history[index].last().map(proof => proof.report)
    let status = report.map(report => report.status).unwrap_or(1)
    let detail = report
      .map(report => report.to_json().stringify())
      .unwrap_or("missing capture")
    { name: point.label(), issue: matrix_issue(status, detail), output: None, }
  })
  @utf8.encode(junit_suite("Multi-instrument matrix", rows)[:])
}

///|
async fn matrix_init(path : String, binding : String, folder : String) -> Int32 {
  let run = load_matrix(read_bytes(path, 262144), read_bytes(binding, 65536))
  let dir = new_output_directory(folder)
  defer dir.close()
  @fs.mkdir((folder + "/attempts")[:], permission=0o700)
  write_file_atomically(folder + "/matrix.json", run.source)
  write_file_atomically(folder + "/layout.json", run.layout)
  let lock = lock_workbench(folder, create=true)
  defer lock.close()
  line(run.report().stringify())
  0
}

///|
async fn matrix_workspace(
  folder : String,
  collect~ : (String, Bytes) -> Unit raise = (_, _) => (),
) -> MatrixRun {
  let run = load_matrix(
    read_bytes(folder + "/matrix.json", 262144),
    read_bytes(folder + "/layout.json", 65536),
  )
  let mut total = 0
  for index in 0..<run.plan.points.length() {
    for attempt in 1..<(MAX_MATRIX_ATTEMPTS + 1) {
      let name = matrix_member(index, attempt)
      let path = folder + "/" + name
      if @fs.exists(path[:]) {
        let data = read_bytes(path, MAX_EVIDENCE_BYTES - total)
        total += data.length()
        run.accept(index, data)
        collect(name, data)
      }
    }
  }
  run
}

///|
async fn matrix_record(
  folder : String,
  board : String,
  condition : String,
  round : Int32,
  confirmed : String,
  retry : Bool,
  timeout : Int32,
) -> Int32 {
  guard condition == confirmed else {
    raise UsageError(
      "confirmed condition does not match the requested matrix point",
    )
  }
  let lock = lock_workbench(folder, create=false)
  defer lock.close()
  let run = matrix_workspace(folder)
  guard run.plan.find(board, condition, round) is Some(index) else {
    raise UsageError(
      "unknown matrix point: " +
      board +
      "/" +
      condition +
      "/" +
      round.to_string(),
    )
  }
  let proof = capture_point(run, folder, index, retry, timeout)
  line(proof.json().stringify())
  proof.report.status
}

///|
async fn capture_point(
  run : MatrixRun,
  folder : String,
  index : Int32,
  retry : Bool,
  timeout : Int32,
) -> BenchProof {
  let previous = run.history[index].last()
  let point = run.plan.points[index]
  if previous is Some(proof) && !retry {
    return proof
  }
  guard !retry || previous is Some(_) else {
    raise UsageError(
      "run the initial matrix capture before requesting a retest",
    )
  }
  let attempt = run.history[index].length() + 1
  guard attempt <= MAX_MATRIX_ATTEMPTS else {
    raise UsageError("matrix attempt limit reached for " + point.label())
  }
  let path = folder + "/" + matrix_member(index, attempt)
  // A killed process can leave an uncommitted .part file. The workspace lock
  // guarantees no live writer is using it, and the durable ZIP stays untouched.
  @fs.remove((path + ".part")[:], allow_missing=true)
  let proof = run_bench_attempt(
    @utf8.encode(point.source[:]),
    run.layout,
    path,
    timeout,
    previous,
  )
  run.history[index].push(proof)
  proof
}

///|
async fn matrix_status(folder : String) -> Int32 {
  let lock = lock_workbench(folder, create=false)
  defer lock.close()
  let run = matrix_workspace(folder)
  line(run.report().stringify())
  run.plan.summarize(run.reports()).status
}

///|
async fn matrix_pack(folder : String, output : String) -> Int32 {
  let lock = lock_workbench(folder, create=false)
  defer lock.close()
  guard !@fs.exists(output[:]) else {
    raise UsageError("expected a new matrix evidence ZIP path")
  }
  let writer = EvidenceWriter::new()
  let run = matrix_workspace(folder, collect=(name, data) => {
    writer.add(name, data[:])
  })
  writer.add("matrix.json", run.source[:])
  writer.add("layout.json", run.layout[:])
  let report = run.report()
  writer.add("report.json", json_bytes(report)[:])
  writer.add("statistics.csv", run.csv()[:])
  writer.add("junit.xml", run.junit()[:])
  let manifest : EvidenceManifest = {
    tool_version: VERSION,
    files: writer.records,
  }
  writer.zip.insert(
    "manifest.json",
    json_bytes(manifest.to_json(format=MATRIX_EVIDENCE_FORMAT))[:],
    compression=Store,
  )
  let data = @zip.write(
    writer.zip,
    max_output_bytes=MAX_EVIDENCE_BYTES,
    fast_store=true,
  )
  write_file_atomically(output, data)
  line(report.stringify())
  0
}

///|
fn matrix_read(data : Bytes) -> MatrixRun raise {
  let files = read_evidence_zip(data[:])
  let reader : EvidenceReader = { files, visited: Map([]), }
  let marker = reader.get("manifest.json", 2097152)
  let manifest = EvidenceManifest::parse(
    @utf8.decode(marker[:]),
    format=MATRIX_EVIDENCE_FORMAT,
  )
  manifest.verify(files)
  let run = load_matrix(
    reader.get("matrix.json", 262144),
    reader.get("layout.json", 65536),
  )
  for index in 0..<run.plan.points.length() {
    for attempt in 1..<(MAX_MATRIX_ATTEMPTS + 1) {
      let name = matrix_member(index, attempt)
      if files.contains(name) {
        run.accept(index, reader.get(name, MAX_EVIDENCE_BYTES))
      }
    }
  }
  reader.match_report("report.json", run.report())
  guard reader.get("statistics.csv", MAX_EVIDENCE_BYTES) == run.csv() &&
    reader.get("junit.xml", MAX_EVIDENCE_BYTES) == run.junit() else {
    raise UsageError(
      "matrix derived evidence does not match offline recomputation",
    )
  }
  for file in manifest.files {
    guard reader.visited.contains(file.path) else {
      raise UsageError("unexpected matrix evidence file: " + file.path)
    }
  }
  run
}

///|
async fn matrix_verify(path : String) -> Int32 {
  let data = read_bytes(path, MAX_EVIDENCE_BYTES)
  let run = matrix_read(data)
  line(run.report().stringify())
  0
}

///|
fn matrix_comparison(
  before : MatrixRun,
  after : MatrixRun,
) -> (Int32, Array[JUnitCase], Json) raise {
  guard before.source == after.source else {
    raise UsageError("matrix plans do not match the approved baseline")
  }
  guard before.plan.summarize(before.reports()).status == 0 else {
    raise UsageError("approved matrix baseline must pass all points")
  }
  let mut status = 0
  let cases = []
  let points = []
  for index, point in before.plan.points {
    let baseline = before.history[index].last().unwrap()
    let (result, detail) = match after.history[index].last() {
      None => (1, Json::object(Map([("reason", Json("missing capture"))])))
      Some(current) => point.plan.compare(baseline.report, current.report)
    }
    if result == 1 || status == 0 {
      status = result
    }
    cases.push({
      name: point.label(),
      issue: matrix_issue(result, detail.stringify()),
      output: None,
    })
    points.push(
      Json::object(
        Map([
          ("point", Json(point.label())),
          ("status", Json(result)),
          ("detail", detail),
        ]),
      ),
    )
  }
  (
    status,
    cases,
    Json::object(
      Map([("status", Json(status)), ("points", Json::array(points))]),
    ),
  )
}

///|
async fn matrix_gate(
  before : String,
  after : String,
  approved : String,
  junit : String,
) -> Int32 {
  guard !@fs.exists(junit[:]) else {
    raise UsageError("expected a new JUnit report path")
  }
  let (status, cases, report) = try {
    let data = read_bytes(before, MAX_EVIDENCE_BYTES)
    guard valid_sha256(approved) && sha256(data[:]) == approved else {
      raise UsageError("matrix baseline SHA-256 does not match")
    }
    matrix_comparison(
      matrix_read(data),
      matrix_read(read_bytes(after, MAX_EVIDENCE_BYTES)),
    )
  } catch {
    error if @aio.is_being_cancelled() => raise error
    error => {
      let reason = failure_message(error)
      (
        1,
        [{ name: "evidence", issue: matrix_issue(1, reason), output: None, }],
        Json::object(Map([("status", Json(1)), ("reason", Json(reason))])),
      )
    }
  }
  write_file_atomically(
    junit,
    @utf8.encode(junit_suite("Multi-instrument matrix gate", cases)[:]),
  )
  line(report.stringify())
  status
}
