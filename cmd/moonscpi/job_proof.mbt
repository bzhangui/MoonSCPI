///|
type JobReader = async (String, Int32) -> Bytes

///|
struct JobProof {
  report : JobReport
  read : JobReader
}

///|
fn job_reader(folder : String) -> JobReader {
  (name, limit) => read_bytes(folder + "/" + name, limit)
}

///|
fn JobReport::junit(self : JobReport) -> String {
  let cases = []
  for group in self.groups {
    for board in group.boards {
      let path = group.zip() + "!" + board.trace
      let reason = board.reason.unwrap_or(board.outcome)
      let issue = match board.status {
        0 => None
        2 => Some(TestFailure(board.outcome, reason, path))
        _ => Some(TestError(board.outcome, reason, path))
      }
      cases.push({
        name: group.group.id + "/" + board.board,
        issue,
        output: Some(path),
      })
    }
  }
  junit_suite(self.work_order, cases, properties=[
    ("job_sha256", self.job_sha256),
  ])
}

///|
fn verify_job_history(bytes : Bytes, report : JobReport) -> Unit raise {
  let parsed = @json.parse(
    @utf8.decode(bytes[:])[:],
    reject_duplicate_keys=true,
  )
  let root = job_fields(parsed, ["format", "boards"], "attempts.json")
  guard root["format"] is String("moonscpi-job-attempts-v1") &&
    root["boards"] is Array(records) else {
    raise UsageError("invalid work order attempt history")
  }
  let mut index = 0
  for group in report.groups {
    for board in group.boards {
      let location = group.group.id + "/" + board.board
      guard records.get(index) is Some(item) else {
        raise UsageError("missing attempt history for " + location)
      }
      index += 1
      let fields = job_fields(
        item,
        ["group", "board", "attempts"],
        "attempt history " + location,
      )
      guard fields["group"] == Json(group.group.id) &&
        fields["board"] == Json(board.board) &&
        fields["attempts"] is Array(attempts) &&
        attempts.length() <= MAX_JOB_ATTEMPTS else {
        raise UsageError("attempt history does not match " + location)
      }
      let mut trace_digest = None
      for attempt in attempts {
        if !(attempt is Null) {
          let trace = checkpoint_trace(attempt, group.plan)
          trace_digest = Some(sha256(json_bytes(trace.to_json())[:]))
        }
      }
      guard trace_digest == Some(board.trace_sha256) else {
        raise UsageError(
          "latest completed attempt does not match selected trace for " +
          location,
        )
      }
    }
  }
  guard index == records.length() else {
    raise UsageError("unexpected boards in attempt history")
  }
}

///|
async fn load_job_proof(
  read : JobReader,
  catalog : String,
  with_history~ : Bool,
) -> JobReport {
  let bytes = read("job.json", 262144)
  let job = load_job(bytes, catalog)
  let report = derive_job_report(job, bytes, read)
  if with_history {
    let history = read("attempts.json", MAX_EVIDENCE_BYTES)
    verify_job_history(history, report)
    report.history_sha256 = Some(sha256(history[:]))
    verify_job_artifact(read, "junit.xml", @utf8.encode(report.junit()[:]))
  }
  verify_job_artifact(read, "summary.json", json_bytes(report.json()))
  verify_job_artifact(read, "summary.csv", @utf8.encode(report.csv()[:]))
  verify_job_artifact(read, "report.html", @utf8.encode(report.html()[:]))
  report
}

///|
fn job_proof_files(report : JobReport, with_history : Bool) -> Array[String] {
  let names = ["job.json", "summary.json", "summary.csv", "report.html"]
  if with_history {
    names.push("attempts.json")
    names.push("junit.xml")
  }
  for group in report.groups {
    names.push(group.zip())
  }
  names
}

///|
const JOB_BUNDLE_FORMAT = "moonscpi-job-bundle-v1"

///|
async fn pack_job_proof(
  folder : String,
  catalog : String,
  output : String,
) -> Int32 {
  guard !output.trim().is_empty() && !@fs.exists(output[:]) else {
    raise UsageError("expected a new work order ZIP path: " + output)
  }
  let with_history = @fs.exists((folder + "/attempts.json")[:]) ||
    @fs.exists((folder + "/junit.xml")[:])
  let source = job_reader(folder)
  let files = Map([])
  let mut total = 0
  // Retain the verified bytes so concurrent edits cannot change what gets packed.
  let report = load_job_proof(
    (name, limit) => {
      let bytes = source(name, limit)
      guard bytes.length() <= MAX_EVIDENCE_BYTES - total else {
        raise UsageError("work order ZIP exceeds the evidence size limit")
      }
      total += bytes.length()
      files[name] = bytes
      bytes
    },
    catalog,
    with_history~,
  )
  let writer = EvidenceWriter::new()
  for name in job_proof_files(report, with_history) {
    writer.add(name, files[name][:])
  }
  let manifest : EvidenceManifest = {
    tool_version: VERSION,
    files: writer.records,
  }
  writer.zip.insert(
    "manifest.json",
    json_bytes(manifest.to_json(format=JOB_BUNDLE_FORMAT))[:],
    compression=Store,
  )
  let zip = @zip.write(
    writer.zip,
    max_output_bytes=MAX_EVIDENCE_BYTES,
    fast_store=true,
  )
  write_file_atomically(output, zip)
  line(
    Json::object(
      Map([
        ("format", Json(JOB_BUNDLE_FORMAT)),
        ("sha256", Json(sha256(zip[:]))),
        ("files", Json(writer.records.length())),
      ]),
    ).stringify(),
  )
  0
}

///|
async fn read_job_zip(path : String, catalog : String) -> JobProof {
  let bytes = read_bytes(path, MAX_EVIDENCE_BYTES)
  let files = read_evidence_zip(bytes[:])
  let reader : EvidenceReader = { files, visited: Map([]), }
  let manifest = EvidenceManifest::parse(
    @utf8.decode(reader.get("manifest.json", 2097152)[:]),
    format=JOB_BUNDLE_FORMAT,
  )
  manifest.verify(files)
  let with_history = files.contains("attempts.json") ||
    files.contains("junit.xml")
  let read : JobReader = (name, limit) => reader.get(name, limit)
  let report = load_job_proof(read, catalog, with_history~)
  for entry in manifest.files {
    guard reader.visited.contains(entry.path) else {
      raise UsageError("unexpected work order ZIP member: " + entry.path)
    }
  }
  { report, read, }
}

///|
async fn open_job_proof(path : String, catalog : String) -> JobProof {
  if @fs.kind(path[:]) is Directory {
    let read = job_reader(path)
    let with_history = @fs.exists((path + "/attempts.json")[:]) ||
      @fs.exists((path + "/junit.xml")[:])
    { report: load_job_proof(read, catalog, with_history~), read, }
  } else {
    read_job_zip(path, catalog)
  }
}

///|
async fn verify_job_zip(path : String, catalog : String) -> Int32 {
  let proof = read_job_zip(path, catalog)
  line(proof.report.json().stringify())
  proof.report.status()
}
