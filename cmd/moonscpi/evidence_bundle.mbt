///|
struct EvidenceWriter {
  zip : @zip.Archive
  records : Array[EvidenceRecord]
  mut total : Int32
}

///|
fn EvidenceWriter::add(
  self : EvidenceWriter,
  path : String,
  bytes : BytesView,
) -> Unit raise UsageError {
  guard evidence_name_valid(path) &&
    self.records.length() + 1 < MAX_EVIDENCE_ENTRIES else {
    raise UsageError("invalid or excessive evidence entries at " + path)
  }
  guard bytes.length() <= MAX_EVIDENCE_BYTES - self.total else {
    raise UsageError("evidence size limit exceeded at " + path)
  }
  self.total += bytes.length()
  self.records.push({ path, size: bytes.length(), digest: sha256(bytes), })
  self.zip.insert(path, bytes, compression=Store)
}

///|
fn json_bytes(value : Json) -> Bytes {
  @utf8.encode((value.stringify() + "\n")[:])
}

///|
async fn EvidenceWriter::load_source(
  self : EvidenceWriter,
  prefix : String,
  folder : String,
) -> BatchArchive {
  BatchArchive::load_from(prefix, (file, limit) => {
    let bytes = read_bytes(folder + "/" + file, limit)
    self.add(prefix + "/" + file, bytes[:])
    @utf8.decode(bytes[:], ignore_bom=true)
  })
}

///|
async fn write_file_atomically(path : String, data : Bytes) -> Unit {
  let partial = path + ".part"
  let file = @fs.open(
    partial[:],
    mode=WriteOnly,
    create_mode=CreateNew,
    permission=0o600,
  )
  errdefer @fs.remove(partial[:], allow_missing=true)
  {
    defer file.close()
    file.write(data)
  }
  @fs.rename(partial[:], path[:], replace=false)
}

///|
async fn pack_evidence(
  baseline : String,
  current : String,
  output : String,
  tolerance_path : String?,
) -> Int32 {
  guard !output.trim().is_empty() && !@fs.exists(output[:]) else {
    raise UsageError("expected a new evidence ZIP path: " + output)
  }
  let tolerance_bytes = match tolerance_path {
    Some(path) => read_bytes(path, 65536)
    None => b"{}\n"
  }
  let writer = EvidenceWriter::new()
  let before = writer.load_source("baseline", baseline)
  let after = writer.load_source("current", current)
  let (zip, manifest, status) = writer.finish(before, after, tolerance_bytes)
  write_file_atomically(output, zip)
  line(evidence_result("created", manifest, status).stringify())
  0
}

///|
fn EvidenceWriter::new() -> EvidenceWriter {
  { zip: @zip.Archive(), records: [], total: 0, }
}

///|
async fn EvidenceWriter::finish(
  self : EvidenceWriter,
  baseline : BatchArchive,
  current : BatchArchive,
  tolerance_bytes : Bytes,
) -> (Bytes, EvidenceManifest, Int32) {
  let tolerance_text = @utf8.decode(tolerance_bytes[:], ignore_bom=true)
  let tolerances = @scpi.Tolerances::parse(tolerance_text[:])
  let input : BatchDiff = { baseline, current, tolerances, }
  self.add("comparison/tolerances.json", tolerance_bytes[:])
  let (status, summary) = input.compute("baseline", "current", VERSION, (
    file,
    report,
  ) => self.add("comparison/" + file, json_bytes(report)[:]))
  self.add("comparison/summary.json", json_bytes(summary)[:])
  let manifest : EvidenceManifest = {
    tool_version: VERSION,
    files: self.records,
  }
  self.zip.insert(
    "manifest.json",
    json_bytes(manifest.to_json())[:],
    compression=Store,
  )
  let zip = @zip.write(
    self.zip,
    max_output_bytes=MAX_EVIDENCE_BYTES,
    fast_store=true,
  )
  (zip, manifest, status)
}

///|
struct EvidenceReader {
  files : Map[String, Bytes]
  visited : Map[String, Bool]
}

///|
fn EvidenceReader::get(
  self : EvidenceReader,
  path : String,
  limit : Int32,
) -> Bytes raise UsageError {
  guard self.files.get(path) is Some(bytes) else {
    raise UsageError("required evidence file missing: " + path)
  }
  guard bytes.length() <= limit else {
    raise UsageError("evidence file exceeds byte limit: " + path)
  }
  self.visited[path] = true
  bytes
}

///|
async fn EvidenceReader::load_batch(
  self : EvidenceReader,
  prefix : String,
) -> BatchArchive {
  BatchArchive::load_from(prefix, (file, limit) => {
    let data = self.get(prefix + "/" + file, limit)
    @utf8.decode(data[:], ignore_bom=true)
  })
}

///|
fn EvidenceReader::match_report(
  self : EvidenceReader,
  path : String,
  report : Json,
) -> Unit raise UsageError {
  guard self.get(path, MAX_EVIDENCE_BYTES) == json_bytes(report) else {
    raise UsageError("recomputed report does not match: " + path)
  }
}

///|
async fn extract_evidence(
  files : Map[String, Bytes],
  manifest : EvidenceManifest,
  target : String,
) -> Unit {
  let directory = new_output_directory(target)
  defer directory.close()
  for entry in manifest.files {
    let path = target + "/" + entry.path
    let end = path.rev_find("/").unwrap()
    @fs.mkdir(path[:end], recursive=true, allow_exist=true, permission=0o700)
    @fs.write_file(
      path[:],
      files[entry.path],
      create_mode=CreateNew,
      permission=0o600,
    )
  }
  let marker = target + "/manifest.json"
  @fs.write_file(
    marker[:],
    files["manifest.json"],
    create_mode=CreateNew,
    permission=0o600,
  )
}

///|
fn evidence_result(
  action : String,
  manifest : EvidenceManifest,
  diff_status : Int32,
) -> Json {
  Json::object(
    Map([
      ("action", Json(action)),
      ("format", Json("moonscpi-evidence-v1")),
      ("files", Json(manifest.files.length())),
      ("diff_status", Json(diff_status)),
      ("baseline_sha256", Json(manifest.baseline_sha256())),
    ]),
  )
}

///|
struct VerifiedEvidence {
  unbound_candidate : Bool
  files : Map[String, Bytes]
  manifest : EvidenceManifest
  diff_status : Int32
  zip_sha256 : String
}

///|
async fn inspect_evidence(
  path : String,
  emit : async (String, Json) -> Unit,
) -> VerifiedEvidence {
  let bytes = read_bytes(path, MAX_EVIDENCE_BYTES)
  inspect_evidence_bytes(bytes, emit)
}

///|
async fn inspect_evidence_bytes(
  bytes : Bytes,
  emit : async (String, Json) -> Unit,
) -> VerifiedEvidence {
  let files = read_evidence_zip(bytes[:])
  let reader = { files, visited: Map([]), }
  let manifest_bytes = reader.get("manifest.json", 2097152)
  let manifest = EvidenceManifest::parse(@utf8.decode(manifest_bytes[:]))
  manifest.verify(files)
  let tolerance_bytes = reader.get("comparison/tolerances.json", 65536)
  let tolerance_text = @utf8.decode(tolerance_bytes[:], ignore_bom=true)
  let input : BatchDiff = {
    baseline: reader.load_batch("baseline"),
    current: reader.load_batch("current"),
    tolerances: @scpi.Tolerances::parse(tolerance_text[:]),
  }
  // Verify the archived comparison byte-for-byte using the writer's time
  // arithmetic. Only a fresh comparison may drive a current gate.
  let historical = manifest.tool_version == "0.29.3" ||
    legacy_rounding(manifest.tool_version)
  let verifier = if historical {
    {
      ..input,
      baseline: { ..input.baseline, writer: manifest.tool_version, },
      current: { ..input.current, writer: manifest.tool_version, },
    }
  } else {
    input
  }
  let (recorded, summary) = verifier.compute(
    "baseline",
    "current",
    manifest.tool_version,
    (file, report) => {
      reader.match_report("comparison/" + file, report)
      if !historical {
        emit(file, report)
      }
    },
  )
  reader.match_report("comparison/summary.json", summary)
  let status = if historical {
    input.compute("baseline", "current", VERSION, emit).0
  } else {
    recorded
  }
  for file in manifest.files {
    guard reader.visited.contains(file.path) else {
      raise UsageError("unexpected evidence file: " + file.path)
    }
  }
  // A pinned self-comparison verifies an existing reference. A separate
  // multi-board candidate needs capture-time links to prove board ownership.
  let unbound_candidate = input.current.batch.boards.length() > 1 &&
    !input.current.capture_bound &&
    manifest.files
    .iter()
    .any(file => {
      if file.path.has_prefix("current/") {
        let peer = "baseline/" + file.path[8:].to_owned()
        files.get(peer) != files.get(file.path)
      } else {
        false
      }
    })
  {
    files,
    manifest,
    unbound_candidate,
    diff_status: status,
    zip_sha256: sha256(bytes[:]),
  }
}

///|
async fn verify_evidence(path : String, extract : String?) -> Int32 {
  let verified = inspect_evidence(path, (_, _) => ())
  if extract is Some(target) {
    extract_evidence(verified.files, verified.manifest, target)
  }
  line(
    evidence_result("verified", verified.manifest, verified.diff_status).stringify(),
  )
  0
}
