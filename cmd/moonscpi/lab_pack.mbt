///|
const LAB_FORMAT = "moonscpi-lab-pack-v1"

///|
fn JobGroup::lab_source(self : JobGroup) -> String {
  self.folder() + "/baseline.zip"
}

///|
fn lab_record(name : String, contents : Bytes) -> EvidenceRecord {
  { path: name, size: contents.length(), digest: sha256(contents[:]), }
}

///|
async fn inspect_lab_group(group : JobGroup, bytes : Bytes) -> Json {
  let evidence = inspect_evidence_bytes(bytes, (_, _) => ())
  let baseline = validate_baseline(group, evidence)
  Json::object(
    Map([
      ("id", Json(group.id)),
      ("baseline_id", Json(group.approval.id)),
      ("baseline_sha256", Json(group.approval.sha256)),
      ("plan_sha256", Json(sha256(evidence.files["baseline/plan.json"][:]))),
      (
        "tolerances_sha256",
        Json(sha256(evidence.files["comparison/tolerances.json"][:])),
      ),
      ("boards", Json(group.batch.boards.length())),
      ("queries_per_board", Json(baseline.plan.requests().length())),
    ]),
  )
}

///|
async fn pack_lab(
  job_path : String,
  catalog_path : String,
  destination : String,
) -> Int32 {
  let config = read_bytes(job_path, 262144)
  let catalog_bytes = read_bytes(catalog_path, 131072)
  let catalog = parse_catalog(
    @utf8.decode(catalog_bytes[:], ignore_bom=true),
    catalog_path,
  )
  let job = parse_job(config, catalog)
  let config_json = @json.parse(@utf8.decode(config[:], ignore_bom=true)[:])
  let fields = job_fields(
    config_json,
    ["format", "work_order", "timeout_ms", "groups"],
    "job",
  )
  guard fields["groups"] is Array(groups) else {
    raise UsageError("invalid job groups")
  }
  for index, group in groups {
    guard group is Object(fields) else { raise UsageError("invalid job group") }
    fields["baseline_zip"] = Json(job.groups[index].lab_source())
  }
  let portable = json_bytes(config_json)
  guard portable.length() <= 262144 else {
    raise UsageError("portable job exceeds size limit")
  }
  let files = [("job.json", portable), ("catalog.json", catalog_bytes)]
  let mut budget = MAX_EVIDENCE_BYTES -
    portable.length() -
    catalog_bytes.length()
  for group in job.groups {
    let bytes = read_bytes(group.source, budget)
    budget -= bytes.length()
    ignore(inspect_lab_group(group, bytes))
    files.push((group.lab_source(), bytes))
  }
  let directory = new_output_directory(destination)
  defer directory.close()
  for group in job.groups {
    let path = destination + "/" + group.folder()
    @fs.mkdir(path[:], permission=0o700)
  }
  let records = []
  for file in files {
    let (name, data) = file
    write_file_atomically(destination + "/" + name, data)
    records.push(lab_record(name, data))
  }
  let manifest : EvidenceManifest = { tool_version: VERSION, files: records, }
  publish_manifest(
    directory,
    destination,
    "manifest.json",
    manifest.to_json(format=LAB_FORMAT),
  )
  check_lab(destination)
}

///|
async fn check_lab(folder : String) -> Int32 {
  let read = job_reader(folder)
  let manifest_bytes = read("manifest.json", 131072)
  let manifest = EvidenceManifest::parse(
    @utf8.decode(manifest_bytes[:]),
    format=LAB_FORMAT,
  )
  let files = Map([("manifest.json", manifest_bytes)])
  let mut budget = MAX_EVIDENCE_BYTES
  for entry in manifest.files {
    let allowed = match entry.path.split("/").to_array() {
      ["job.json" | "catalog.json"] => true
      [directory, "baseline.zip"] =>
        directory.has_prefix("group-") &&
        directory.length() > 6 &&
        valid_group_id(directory[6:].to_owned())
      _ => false
    }
    guard allowed else {
      raise UsageError("unexpected lab pack file: " + entry.path)
    }
    guard entry.size <= budget else {
      raise UsageError("lab pack exceeds size limit")
    }
    files[entry.path] = read(entry.path, entry.size)
    budget -= entry.size
  }
  manifest.verify(files)
  let reader : EvidenceReader = { files, visited: Map([]), }
  let catalog = parse_catalog(
    @utf8.decode(reader.get("catalog.json", 131072)[:], ignore_bom=true),
    "catalog.json",
  )
  let job = parse_job(reader.get("job.json", 262144), catalog)
  let results = []
  for group in job.groups {
    guard group.source == group.lab_source() else {
      raise UsageError("unexpected baseline path for " + group.id)
    }
    results.push(
      inspect_lab_group(group, reader.get(group.source, MAX_EVIDENCE_BYTES)),
    )
  }
  for entry in manifest.files {
    guard reader.visited.contains(entry.path) else {
      raise UsageError("unexpected lab pack file: " + entry.path)
    }
  }
  line(
    Json::object(
      Map([
        ("format", Json(LAB_FORMAT)),
        ("work_order", Json(job.work_order)),
        ("groups", Json::array(results)),
      ]),
    ).stringify(),
  )
  0
}
