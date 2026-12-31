///|
const BENCH_EVIDENCE_FORMAT = "moonscpi-bench-evidence-v1"

///|
struct BenchProof {
  captures : Array[@scpi.BenchCapture]
  plan : @scpi.BenchPlan
  source : Bytes
  layout : Bytes
  report : @scpi.BenchReport
  number : Int32
  parent : String?
  digest : String
}

///|
fn bench_read_proof(data : Bytes) -> BenchProof raise {
  let files = read_evidence_zip(data[:])
  let reader : EvidenceReader = { files, visited: Map([]), }
  let marker = reader.get("manifest.json", 2097152)
  let manifest = EvidenceManifest::parse(
    @utf8.decode(marker[:]),
    format=BENCH_EVIDENCE_FORMAT,
  )
  manifest.verify(files)
  let source = reader.get("plan.json", 262144)
  let plan = @scpi.BenchPlan::parse(@utf8.decode(source[:], ignore_bom=true)[:])
  let layout = reader.get("layout.json", 65536)
  ignore(plan.bind(@utf8.decode(layout[:], ignore_bom=true)[:]))
  let meta = reader.get("attempt.json", 2048)
  let fields = job_fields(
    @json.parse(@utf8.decode(meta[:])[:], reject_duplicate_keys=true),
    ["format", "number", "previous_sha256"],
    "bench attempt",
  )
  guard fields["format"] is String("moonscpi-bench-attempt-v1") &&
    fields["number"] is Number(number, repr=_) &&
    number >= 1.0 &&
    number <= 128.0 &&
    number == number.to_int().to_double() else {
    raise UsageError("invalid bench attempt")
  }
  let parent = match fields["previous_sha256"] {
    Null if number == 1.0 => None
    String(digest) if number > 1.0 && valid_sha256(digest) => Some(digest)
    _ => raise UsageError("invalid bench attempt parent")
  }
  let captures = plan.roles.map(role => {
    let raw = reader.get("roles/" + role.name + ".json", 12582912)
    @scpi.BenchCapture::parse(@utf8.decode(raw[:])[:])
  })
  if plan.stability is Some(rule) {
    let raw = reader.get("stability.json", 65536)
    guard @json.parse(@utf8.decode(raw[:])[:]) is Array(items) &&
      items.length() <= 1024 else {
      raise UsageError("invalid stability evidence")
    }
    let samples = []
    for item in items {
      guard item is Number(value, repr=_) &&
        value.is_finite() &&
        !rule.ready(samples) else {
        raise UsageError("invalid stability sample")
      }
      samples.push(value)
    }
    guard rule.ready(samples) || !captures.iter().any(c => c.window is Some(_)) else {
      raise UsageError("measurement before stable input")
    }
  }
  let report = if legacy_rounding(manifest.tool_version) {
    plan.evaluate_legacy_archive(captures)
  } else if manifest.tool_version == "0.29.3" {
    plan.evaluate_v293_archive(captures)
  } else {
    plan.evaluate(captures)
  }
  reader.match_report("report.json", report.to_json())
  for file in manifest.files {
    guard reader.visited.contains(file.path) else {
      raise UsageError("unexpected bench evidence file: " + file.path)
    }
  }
  {
    plan,
    source,
    layout,
    report,
    captures,
    number: number.to_int(),
    parent,
    digest: sha256(data[:]),
  }
}

///|
fn BenchProof::json(self : BenchProof) -> Json {
  Json::object(
    Map([
      ("format", Json("moonscpi-bench-result-v1")),
      ("attempt", Json(self.number)),
      (
        "previous_sha256",
        self.parent.map(digest => Json(digest)).unwrap_or(Json::null()),
      ),
      ("sha256", Json(self.digest)),
      ("report", self.report.to_json()),
    ]),
  )
}

///|
async fn bench_verify(path : String, previous : String?) -> Int32 {
  let proof = bench_read_proof(read_bytes(path, MAX_EVIDENCE_BYTES))
  if previous is Some(path) {
    let parent = bench_read_proof(read_bytes(path, MAX_EVIDENCE_BYTES))
    guard proof.source == parent.source &&
      proof.number == parent.number + 1 &&
      proof.parent == Some(parent.digest) else {
      raise UsageError("inconsistent bench attempt history")
    }
  }
  line(proof.json().stringify())
  0
}

///|
async fn bench_capture_locked(
  plan : @scpi.BenchPlan,
  bindings : Array[@scpi.Board],
  samples : Array[Double],
  timeout_ms : Int32,
  audit~ : Bool = false,
  approved~ : Array[@scpi.Readiness] = [],
) -> Array[@scpi.BenchCapture] {
  let home = match @env.get_env_var("LOCALAPPDATA") {
    Some(path) => Some(path)
    None => @env.get_env_var("HOME")
  }
  let directory = match @env.get_env_var("MOONSCPI_BENCH_LOCK_DIR") {
    Some(path) => path
    None =>
      match home {
        Some(home) => home + "/.moonscpi-bench-locks"
        None =>
          raise UsageError(
            "set MOONSCPI_BENCH_LOCK_DIR to a writable directory",
          )
      }
  }
  @fs.mkdir(directory[:], allow_exist=true, permission=0o700)
  // Sort endpoint keys, so two overlapping work orders take locks in the same order.
  let paths = bindings.map(board => {
    let key = board.endpoint.key()
    sha256(@utf8.encode(key[:])[:])
  })
  paths.sort()
  let locks : Array[@fs.File] = []
  defer (for file in locks {
    file.close()
  })
  @aio.with_timeout(10000, () => {
    for path in paths {
      let file = @fs.open(
        (directory + "/" + path + ".lock")[:],
        mode=ReadWrite,
        create_mode=OpenOrCreate,
        permission=0o600,
      )
      locks.push(file)
      while !file.try_lock(Exclusive) {
        @aio.sleep(25)
      }
    }
  })
  @runner.capture_bench(
    plan,
    bindings,
    timeout_ms~,
    samples~,
    audit~,
    approved~,
  )
}

///|
async fn run_bench_attempt(
  source : Bytes,
  layout : Bytes,
  output : String,
  timeout_ms : Int32,
  previous : BenchProof?,
  approved~ : Array[@scpi.Readiness] = [],
) -> BenchProof {
  guard !output.trim().is_empty() && !@fs.exists(output[:]) else {
    raise UsageError("expected a new bench evidence ZIP path: " + output)
  }
  let number = previous.map(proof => proof.number + 1).unwrap_or(1)
  guard number <= 128 else { raise UsageError("bench attempt limit exceeded") }
  let parent = previous.map(proof => proof.digest)
  let plan = @scpi.BenchPlan::parse(@utf8.decode(source[:], ignore_bom=true)[:])
  let bindings = plan.bind(@utf8.decode(layout[:], ignore_bom=true)[:])
  let samples = []
  let captures = bench_capture_locked(
    plan,
    bindings,
    samples,
    timeout_ms,
    approved~,
  )
  let report = plan.evaluate(captures)
  let writer = EvidenceWriter::new()
  let header = Json::object(
    Map([
      ("format", Json("moonscpi-bench-attempt-v1")),
      ("number", Json(number)),
      (
        "previous_sha256",
        parent.map(digest => Json(digest)).unwrap_or(Json::null()),
      ),
    ]),
  )
  if plan.stability is Some(_) {
    writer.add(
      "stability.json",
      json_bytes(Json::array(samples.map(v => Json(v))))[:],
    )
  }
  writer.add("attempt.json", json_bytes(header)[:])
  writer.add("plan.json", source[:])
  writer.add("layout.json", layout[:])
  for capture in captures {
    writer.add(
      "roles/" + capture.role + ".json",
      json_bytes(capture.to_json())[:],
    )
  }
  writer.add("report.json", json_bytes(report.to_json())[:])
  let manifest : EvidenceManifest = {
    tool_version: VERSION,
    files: writer.records,
  }
  writer.zip.insert(
    "manifest.json",
    json_bytes(manifest.to_json(format=BENCH_EVIDENCE_FORMAT))[:],
    compression=Store,
  )
  let zip = @zip.write(
    writer.zip,
    max_output_bytes=MAX_EVIDENCE_BYTES,
    fast_store=true,
  )
  write_file_atomically(output, zip)
  {
    plan,
    source,
    layout,
    report,
    number,
    parent,
    captures,
    digest: sha256(zip[:]),
  }
}

///|
async fn bench_gate(
  before : String,
  after : String,
  approved_sha256 : String,
  junit : String,
) -> Int32 {
  guard !junit.trim().is_empty() && !@fs.exists(junit[:]) else {
    raise UsageError("expected a new bench JUnit report path: " + junit)
  }
  let result = try {
    let baseline = bench_read_proof(read_bytes(before, MAX_EVIDENCE_BYTES))
    guard valid_sha256(approved_sha256) && baseline.digest == approved_sha256 else {
      raise UsageError("bench baseline SHA-256 does not match")
    }
    let current = bench_read_proof(read_bytes(after, MAX_EVIDENCE_BYTES))
    guard baseline.source == current.source else {
      raise UsageError("bench plans do not match the approved baseline")
    }
    baseline.plan.compare(baseline.report, current.report)
  } catch {
    error if @aio.is_being_cancelled() => raise error
    error =>
      (
        1,
        Json::object(
          Map([("status", Json(1)), ("reason", Json(failure_message(error)))]),
        ),
      )
  }
  let (status, comparison) = result
  let message = comparison.stringify()
  let issue = match status {
    0 => None
    2 =>
      Some(TestFailure("regression", "bench measurement regression", message))
    _ =>
      Some(
        TestError("incomparable", "bench evidence is not comparable", message),
      )
  }
  let xml = junit_suite("Multi-instrument bench gate", [
    { name: "bench", issue, output: None, },
  ])
  write_file_atomically(junit, @utf8.encode(xml[:]))
  line(message)
  status
}

///|
// Only historical releases may use legacy arithmetic. Unknown versions
// never trigger a fallback when verification fails.
fn legacy_rounding(version : String) -> Bool {
  if version == "0.29.1" || version == "0.29.2" {
    return true
  }
  for minor in 0..<=29 {
    if version == "0." + minor.to_string() + ".0" {
      return true
    }
  }
  false
}
