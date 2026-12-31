///|
fn check_instrument(
  observed : InstrumentVersion,
  expected : InstrumentVersion,
) -> Unit raise GatePolicyError {
  guard observed == expected else {
    raise GatePolicyError(
      "instrument mismatch: expected " +
      expected.description() +
      ", observed " +
      observed.description(),
    )
  }
}

///|
async fn validate_baseline(
  group : JobGroup,
  evidence : VerifiedEvidence,
) -> BatchArchive {
  guard evidence.manifest.baseline_sha256() == group.approval.sha256 else {
    raise UsageError("approved fingerprint mismatch for " + group.id)
  }
  let reader : EvidenceReader = { files: evidence.files, visited: Map([]), }
  let batch = reader.load_batch("baseline")
  let boards = Map([])
  for board in group.batch.boards {
    boards[board.id.to_lower()] = true
  }
  guard batch.batch.boards.length() == group.batch.boards.length() else {
    raise UsageError(
      "approved baseline must contain the same board IDs for " + group.id,
    )
  }
  for board in batch.batch.boards {
    guard boards.contains(board.id.to_lower()) else {
      raise UsageError(
        "approved baseline has unexpected board " + board.id + " in " + group.id,
      )
    }
    check_baseline_board(
      batch,
      board,
      group.approval.selector.instrument,
      group.id,
    )
  }
  batch
}

///|
async fn check_baseline_board(
  archive : BatchArchive,
  board : @scpi.Board,
  expected : InstrumentVersion,
  location : String,
) -> Unit {
  let location = location + "/" + board.id
  let report = archive.read_session(board).1
  guard report.status() == 0 else {
    raise UsageError("approved baseline measurement must pass: " + location)
  }
  check_instrument(
    parse_instrument_version(report.identity, location),
    expected,
  )
}

///|
async fn capture_job_group(
  group : JobGroup,
  template : VerifiedEvidence,
  baseline : BatchArchive,
  folder : String,
  timeout_ms : Int32,
) -> Unit {
  assemble_job_group(group, template, baseline, folder, timeout_ms, board => {
    capture_job_trace(group, baseline.plan, board, timeout_ms)
  })
}

///|
async fn capture_job_trace(
  group : JobGroup,
  plan : @scpi.Plan,
  board : @scpi.Board,
  timeout_ms : Int32,
) -> @scpi.Trace {
  let expected = group.approval.selector.instrument
  @runner.capture_checked(
    plan,
    board.host,
    identity => {
      check_instrument(
        parse_instrument_version(Some(identity), "*IDN?"),
        expected,
      ) catch {
        GatePolicyError(message) => raise @scpi.MeasurementError(message)
      }
    },
    port=board.port,
    timeout_ms~,
  )
}

///|
async fn assemble_job_group(
  group : JobGroup,
  template : VerifiedEvidence,
  baseline : BatchArchive,
  folder : String,
  timeout_ms : Int32,
  get_trace : async (@scpi.Board) -> @scpi.Trace,
) -> Unit {
  let destination = folder + "/" + group.folder()
  let group_directory = new_output_directory(destination)
  defer group_directory.close()
  let current = destination + "/batch"
  let directory = new_output_directory(current)
  defer directory.close()
  @fs.write_file(
    (current + "/plan.json")[:],
    template.files["baseline/plan.json"],
    create_mode=CreateNew,
    permission=0o600,
  )
  write_artifact(directory, "batch.json", group.batch_source)
  let started = @env.now()
  let results = []
  for index, board in group.batch.boards {
    let session = open_archive(
      current + "/board-" + board.id,
      baseline.plan_source,
    )
    defer session.directory.close()
    let trace = get_trace(board)
    let report = baseline.plan.evaluate(trace)
    let binding = board_binding(
      board.id,
      index,
      started.to_double(),
      group.batch_source,
      baseline.plan_source,
      trace.to_json().stringify() + "\n",
    )
    let digest = session.finish(
      trace,
      report,
      baseline.plan.requests().length(),
      timeout_ms,
      binding~,
    )
    results.push(
      BoardResult::from_report(board.id, report, session_digest=digest),
    )
  }
  ignore(
    write_batch_result(
      directory,
      current,
      group.id,
      results,
      started,
      timeout_ms,
      "capture",
    ),
  )
  let writer = EvidenceWriter::new()
  let reader : EvidenceReader = { files: template.files, visited: Map([]), }
  let before = BatchArchive::load_from("baseline", (file, limit) => {
    let path = "baseline/" + file
    let bytes = reader.get(path, limit)
    writer.add(path, bytes[:])
    @utf8.decode(bytes[:], ignore_bom=true)
  })
  let after = writer.load_source("current", current)
  let (zip, manifest, _) = writer.finish(
    before,
    after,
    template.files["comparison/tolerances.json"],
  )
  guard manifest.baseline_sha256() == group.approval.sha256 else {
    raise UsageError("archived baseline fingerprint changed for " + group.id)
  }
  write_file_atomically(destination + "/evidence.zip", zip)
}

///|
async fn run_job(
  job_path : String,
  catalog : String,
  folder : String,
  emit~ : Bool = true,
) -> Int32 {
  guard !folder.trim().is_empty() && !@fs.exists(folder[:]) else {
    raise UsageError("expected a new work order output directory: " + folder)
  }
  let bytes = read_bytes(job_path, 262144)
  let job = load_job(bytes, catalog)
  // Inspect all configurations before the first instrument connection.
  for group in job.groups {
    let evidence = inspect_evidence(group.source, (_, _) => ())
    ignore(validate_baseline(group, evidence))
  }
  let directory = new_output_directory(folder)
  defer directory.close()
  @fs.write_file(
    (folder + "/job.json")[:],
    bytes,
    create_mode=CreateNew,
    permission=0o600,
  )
  for group in job.groups {
    // Revalidate the exact snapshot used for capture after checking the full work order.
    let evidence = inspect_evidence(group.source, (_, _) => ())
    let baseline = validate_baseline(group, evidence)
    capture_job_group(group, evidence, baseline, folder, job.timeout_ms)
  }
  let report = derive_job_report(job, bytes, job_reader(folder))
  write_job_report(directory, folder, report)
  if emit {
    line(report.json().stringify())
  }
  report.status()
}

///|
async fn write_job_report(
  directory : @fs.Directory,
  folder : String,
  report : JobReport,
) -> Unit {
  write_artifact(directory, "report.html", report.html())
  write_artifact(directory, "summary.csv", report.csv())
  publish_manifest(directory, folder, "summary.json", report.json())
}

///|
async fn verify_job(folder : String, catalog : String) -> Int32 {
  let report = load_job_proof(
    job_reader(folder),
    catalog,
    with_history=@fs.exists((folder + "/attempts.json")[:]) ||
      @fs.exists((folder + "/junit.xml")[:]),
  )
  line(report.json().stringify())
  report.status()
}

///|
async fn verify_job_artifact(
  read : JobReader,
  filename : String,
  expected : Bytes,
  subject~ : String = "work order",
) -> Unit {
  let message = "recomputed " + subject + " does not match " + filename
  let stored = read(filename, expected.length()) catch {
    error => raise UsageError(message + ": " + failure_message(error))
  }
  guard stored == expected else { raise UsageError(message) }
}
