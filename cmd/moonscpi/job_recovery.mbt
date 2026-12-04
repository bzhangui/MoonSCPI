///|
const MAX_JOB_ATTEMPTS = 128

///|
fn job_workers(args : ArrayView[String]) -> Int32 raise UsageError {
  match args {
    [] => 1
    ["--parallel", count] => number(count, "parallel", 16)
    _ => raise UsageError("expected optional --parallel N")
  }
}

///|
struct Workbench {
  folder : String
  job : BenchJob
  bytes : Bytes
}

///|
async fn lock_workbench(folder : String, create~ : Bool) -> @fs.File {
  let file = @fs.open(
    (folder + "/workspace.lock")[:],
    mode=ReadWrite,
    create_mode=if create { CreateNew } else { OpenExisting },
    permission=0o600,
  )
  errdefer file.close()
  guard file.try_lock(Exclusive) else {
    raise UsageError("work order workspace is busy: " + folder)
  }
  file
}

///|
async fn load_workbench(folder : String, catalog : String) -> Workbench {
  let bytes = read_bytes(folder + "/job.json", 262144)
  { folder, job: load_job(bytes, catalog), bytes, }
}

///|
fn Workbench::group_path(self : Workbench, group : JobGroup) -> String {
  self.folder + "/" + group.folder()
}

///|
async fn Workbench::template(
  self : Workbench,
  group : JobGroup,
) -> (VerifiedEvidence, BatchArchive) {
  let evidence = inspect_evidence(self.group_path(group) + "/baseline.zip", (
    _,
    _,
  ) => ())
  (evidence, validate_baseline(group, evidence))
}

///|
async fn start_recoverable_job(
  path : String,
  catalog : String,
  folder : String,
  workers : Int32,
) -> Int32 {
  let bytes = read_bytes(path, 262144)
  let job = load_job(bytes, catalog)
  let bench : Workbench = { folder, job, bytes, }
  let directory = new_output_directory(folder)
  defer directory.close()
  let lock = lock_workbench(folder, create=true)
  defer lock.close()
  for group in job.groups {
    let bytes = read_bytes(group.source, MAX_EVIDENCE_BYTES)
    let evidence = inspect_evidence_bytes(bytes, (_, _) => ())
    ignore(validate_baseline(group, evidence))
    let target = bench.group_path(group)
    @fs.mkdir(target[:], permission=0o700)
    write_file_atomically(target + "/baseline.zip", bytes)
  }
  // An initialized workspace can resume using its own baseline snapshots.
  write_file_atomically(folder + "/job.json", bytes)
  bench.capture(workers, None)
}

///|
fn checkpoint_trace(checkpoint : Json, plan : @scpi.Plan) -> @scpi.Trace raise {
  let fields = job_fields(
    checkpoint,
    ["started_unix_ms", "finished_unix_ms", "trace"],
    "capture checkpoint",
  )
  for name in ["started_unix_ms", "finished_unix_ms"] {
    guard fields[name] is Number(time, repr=_) &&
      time >= 0.0 &&
      time < 9007199254740992.0 &&
      time == time.to_int64().to_double() else {
      raise UsageError("invalid capture checkpoint timestamp: " + name)
    }
  }
  let trace = @scpi.Trace::parse(fields["trace"].stringify()[:])
  ignore(plan.evaluate(trace))
  trace
}

///|
async fn read_checkpoints(path : String, plan : @scpi.Plan) -> Array[Json] {
  let records = []
  if !@fs.exists(path[:]) {
    return records
  }
  let entries = @fs.readdir(path[:])
  let mut remaining = MAX_EVIDENCE_BYTES
  guard entries.length() <= MAX_JOB_ATTEMPTS else {
    raise UsageError("too many capture attempts: " + path)
  }
  for index in 0..<entries.length() {
    let attempt = path + "/" + (index + 1).to_string()
    guard @fs.kind(attempt[:], follow_symlink=false) is Directory else {
      raise UsageError("invalid capture attempt directory: " + attempt)
    }
    let marker = attempt + "/checkpoint.json"
    if @fs.exists(marker[:]) {
      let limit = if remaining < 12582912 { remaining } else { 12582912 }
      let bytes = read_bytes(marker, limit)
      remaining -= bytes.length()
      let checkpoint = @json.parse(
        @utf8.decode(bytes[:])[:],
        reject_duplicate_keys=true,
      )
      ignore(checkpoint_trace(checkpoint, plan))
      records.push(checkpoint)
    } else {
      records.push(Json::null())
    }
  }
  records
}

///|
fn latest_checkpoint(checkpoints : Array[Json]) -> Json? {
  for index = checkpoints.length() - 1; index >= 0; index = index - 1 {
    let capture = checkpoints[index]
    if !(capture is Null) {
      return Some(capture)
    }
  }
  None
}

///|
async fn capture_checkpoint(
  folder : String,
  index : Int32,
  group : JobGroup,
  plan : @scpi.Plan,
  board : @scpi.Board,
  timeout_ms : Int32,
) -> Unit {
  @fs.mkdir(folder[:], allow_exist=true, permission=0o700)
  let attempt = folder + "/" + index.to_string()
  @fs.mkdir(attempt[:], permission=0o700)
  let started = @env.now()
  let trace = capture_job_trace(group, plan, board, timeout_ms)
  let checkpoint = Json::object(
    Map([
      ("started_unix_ms", Json(started.to_double())),
      ("finished_unix_ms", Json(@env.now().to_double())),
      ("trace", trace.to_json()),
    ]),
  )
  write_file_atomically(attempt + "/checkpoint.json", json_bytes(checkpoint))
}

///|
async fn Workbench::capture(
  self : Workbench,
  workers : Int32,
  target : (String, String)?,
) -> Int32 {
  let queues : Map[(String, Int32), Array[async () -> Unit]] = Map([])
  let mut reused = 0
  let mut captured = 0
  for group in self.job.groups {
    let (_, baseline) = self.template(group)
    let plan = baseline.plan
    for board in group.batch.boards {
      let path = self.group_path(group) + "/board-" + board.id
      let checkpoints = read_checkpoints(path, plan)
      let complete = latest_checkpoint(checkpoints) is Some(_)
      if target is Some(selection) {
        if selection != (group.id, board.id) {
          continue
        }
        guard complete else {
          raise UsageError(
            "resume unfinished board before retesting " +
            group.id +
            "/" +
            board.id,
          )
        }
      } else if complete {
        reused += 1
        continue
      }
      let index = checkpoints.length() + 1
      guard index <= MAX_JOB_ATTEMPTS else {
        raise UsageError(
          "capture attempt limit exceeded: " + group.id + "/" + board.id,
        )
      }
      let endpoint = (board.host.to_lower(), board.port)
      let lane = queues.get(endpoint).unwrap_or([])
      lane.push(() => {
        capture_checkpoint(path, index, group, plan, board, self.job.timeout_ms)
      })
      queues[endpoint] = lane
      captured += 1
    }
  }
  guard target is None || captured == 1 else {
    raise UsageError("unknown group and board for retest")
  }
  let lanes = []
  for _, queue in queues {
    lanes.push(async fn() {
      for capture in queue {
        capture()
      }
    })
  }
  ignore(@aio.all(lanes[:], max_concurrent=workers))
  line(
    Json::object(
      Map([
        ("format", Json("moonscpi-job-checkpoint-v1")),
        ("work_order", Json(self.job.work_order)),
        ("captured", Json(captured)),
        ("reused", Json(reused)),
      ]),
    ).stringify(),
  )
  0
}

///|
async fn resume_recoverable_job(
  folder : String,
  catalog : String,
  workers : Int32,
  target : (String, String)?,
) -> Int32 {
  let lock = lock_workbench(folder, create=false)
  defer lock.close()
  load_workbench(folder, catalog).capture(workers, target)
}

///|
async fn snapshot_workbench(
  folder : String,
  catalog : String,
  destination : String,
) -> Int32 {
  let lock = lock_workbench(folder, create=false)
  defer lock.close()
  let bench = load_workbench(folder, catalog)
  let histories = []
  let traces = Map([])
  let mut retained = 0
  for group in bench.job.groups {
    let (_, baseline) = bench.template(group)
    for board in group.batch.boards {
      let path = bench.group_path(group) + "/board-" + board.id
      let attempts = read_checkpoints(path, baseline.plan)
      guard latest_checkpoint(attempts) is Some(capture) else {
        raise UsageError(
          "resume unfinished board before creating a snapshot: " +
          group.id +
          "/" +
          board.id,
        )
      }
      traces[(group.id, board.id)] = checkpoint_trace(capture, baseline.plan)
      let history = Json::object(
        Map([
          ("group", Json(group.id)),
          ("board", Json(board.id)),
          ("attempts", Json::array(attempts)),
        ]),
      )
      retained += @utf8.encode(history.stringify()[:]).length()
      guard retained <= MAX_EVIDENCE_BYTES - 4096 else {
        raise UsageError(
          "work order attempt history exceeds the portable evidence size limit",
        )
      }
      histories.push(history)
    }
  }
  let directory = new_output_directory(destination)
  defer directory.close()
  write_file_atomically(destination + "/job.json", bench.bytes)
  for group in bench.job.groups {
    let (template, baseline) = bench.template(group)
    assemble_job_group(
      group,
      template,
      baseline,
      destination,
      bench.job.timeout_ms,
      board => traces[(group.id, board.id)],
    )
  }
  let report = derive_job_report(
    bench.job,
    bench.bytes,
    job_reader(destination),
  )
  let history = Json::object(
    Map([
      ("format", Json("moonscpi-job-attempts-v1")),
      ("boards", Json::array(histories)),
    ]),
  )
  let history_bytes = json_bytes(history)
  write_file_atomically(destination + "/attempts.json", history_bytes)
  report.history_sha256 = Some(sha256(history_bytes[:]))
  write_artifact(directory, "junit.xml", report.junit())
  write_job_report(directory, destination, report)
  line(report.json().stringify())
  report.status()
}
