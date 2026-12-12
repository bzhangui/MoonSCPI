///|
const VERSION = "0.15.0"

///|
const HELP =
  #|moonscpi check PLAN [--json]
  #|moonscpi run PLAN HOST PORT [--timeout-ms N] [--csv] [--output-dir NEW_DIR]
  #|moonscpi batch PLAN BATCH NEW_DIR [--timeout-ms N]
  #|moonscpi batch-replay ARCHIVE NEW_DIR
  #|moonscpi batch-diff BASELINE CURRENT NEW_DIR [--tolerances JSON]
  #|moonscpi bundle BASELINE CURRENT NEW_ZIP [--tolerances JSON]
  #|moonscpi bundle-verify ZIP [--extract NEW_DIR]
  #|moonscpi bundle-gate ZIP --baseline-sha256 SHA256 --junit NEW_FILE
  #|moonscpi bundle-gate ZIP --catalog JSON --board-model MODEL --hardware-revision REV --junit NEW_FILE
  #|moonscpi probe HOST PORT [--timeout-ms N]
  #|moonscpi job-run JOB --catalog JSON --output-dir NEW_DIR
  #|moonscpi job-verify ARCHIVE --catalog JSON
  #|moonscpi job-start JOB --catalog JSON --workspace NEW_DIR [--parallel N]
  #|moonscpi job-resume WORKSPACE --catalog JSON [--parallel N]
  #|moonscpi job-retest WORKSPACE GROUP BOARD --catalog JSON
  #|moonscpi job-snapshot WORKSPACE --catalog JSON --output-dir NEW_DIR
  #|moonscpi job-pack ARCHIVE --catalog JSON --output NEW_ZIP
  #|moonscpi job-verify-zip ZIP --catalog JSON
  #|moonscpi job-compare BEFORE AFTER --catalog JSON
  #|moonscpi job-trend --catalog JSON ORDER ORDER [ORDER ...]
  #|moonscpi lab-pack JOB --catalog JSON --output-dir NEW_DIR
  #|moonscpi lab-check LAB_DIR
  #|moonscpi baseline-review BEFORE_ZIP CANDIDATE_ZIP --catalog JSON --baseline-id ID
  #|moonscpi baseline-promote BEFORE_ZIP CANDIDATE_ZIP --catalog JSON --baseline-id ID --review-sha256 HASH --new-id NEW_ID --approved-by NAME --reason TEXT --output-dir NEW_DIR
  #|moonscpi simulate CONFIG
  #|moonscpi demo NEW_DIR
  #|moonscpi demo-verify DIR
  #|moonscpi demo-config NEW_DIR
  #|moonscpi bench-check PLAN LAYOUT
  #|moonscpi bench-run PLAN LAYOUT NEW_ZIP [--timeout-ms N]
  #|moonscpi bench-retest PREVIOUS_ZIP LAYOUT NEW_ZIP [--timeout-ms N]
  #|moonscpi bench-verify ZIP [--previous PREVIOUS_ZIP]
  #|moonscpi bench-gate BASELINE CURRENT --baseline-sha256 SHA256 --junit NEW_FILE
  #|moonscpi demo-bench NEW_DIR
  #|moonscpi matrix-run|matrix-resume|matrix-retest-failed --parallel N --simulated|--confirm BOARD CONDITION [--stop-on-error] WORKSPACE ...
  #|moonscpi matrix-trend NEW_DIR --baseline-sha256 SHA256 [--strict] BASELINE CURRENT ...
  #|moonscpi endurance PLAN HOST PORT NEW_DIR CYCLES|SECONDSs INTERVAL_MS [--virtual]
  #|moonscpi endurance-resume DIR
  #|moonscpi endurance-verify DIR
  #|moonscpi matrix-init PLAN LAYOUT NEW_DIR
  #|moonscpi matrix-record WORKSPACE BOARD CONDITION ROUND --confirm CONDITION [--timeout-ms N]
  #|moonscpi matrix-retest WORKSPACE BOARD CONDITION ROUND --confirm CONDITION [--timeout-ms N]
  #|moonscpi matrix-status WORKSPACE
  #|moonscpi matrix-pack WORKSPACE NEW_ZIP
  #|moonscpi matrix-verify ZIP
  #|moonscpi matrix-gate BASELINE CURRENT --baseline-sha256 SHA256 --junit NEW_FILE
  #|moonscpi capture PLAN HOST PORT [--timeout-ms N]
  #|moonscpi replay PLAN TRACE [--csv]
  #|moonscpi --version

///|
suberror UsageError {
  UsageError(String)
}

///|
async fn read_bytes(path : String, limit : Int32) -> Bytes {
  guard @fs.kind(path[:]) is Regular else {
    raise UsageError("expected a regular file: " + path)
  }
  let file = @fs.open(path[:], mode=ReadOnly)
  defer file.close()
  guard file.kind() is Regular else {
    raise UsageError("expected a regular file: " + path)
  }
  let length = file.size()
  guard length <= limit.to_int64() else {
    raise UsageError("file exceeds byte limit: " + path)
  }
  let data = file.read_exactly(length.to_int())
  guard file.read_some(max_len=1) is None else {
    raise UsageError("file grew during reading: " + path)
  }
  data
}

///|
async fn read_text(path : String, limit : Int32) -> String {
  @utf8.decode(read_bytes(path, limit)[:], ignore_bom=true)
}

///|
fn number(value : String, name : String, max : Int32) -> Int32 raise UsageError {
  guard !value.is_empty() &&
    value.iter().all(char => char >= '0' && char <= '9') else {
    raise UsageError(name + " must be an integer from 1 to " + max.to_string())
  }
  let number = @string.parse_int(value[:]) catch {
    _ =>
      raise UsageError(
        name + " must be an integer from 1 to " + max.to_string(),
      )
  }
  guard number >= 1 && number <= max else {
    raise UsageError(name + " must be an integer from 1 to " + max.to_string())
  }
  number
}

///|
struct RunOptions {
  timeout_ms : Int32
  csv : Bool
  output_dir : String?
}

///|
fn run_options(
  args : ArrayView[String],
  is_run : Bool,
) -> RunOptions raise UsageError {
  let mut timeout = None
  let mut csv = false
  let mut output_dir = None
  let mut index = 0
  while index < args.length() {
    match args[index] {
      "--timeout-ms" if timeout is None && args.get(index + 1) is Some(value) => {
        timeout = Some(number(value, "timeout", 60000))
        index += 2
      }
      "--csv" if is_run && !csv => {
        csv = true
        index += 1
      }
      "--output-dir" if is_run &&
        output_dir is None &&
        args.get(index + 1) is Some(path) &&
        !path.trim().is_empty() &&
        !path.has_prefix("--") => {
        output_dir = Some(path)
        index += 2
      }
      flag => raise UsageError("invalid option: " + flag)
    }
  }
  { timeout_ms: timeout.unwrap_or(3000), csv, output_dir, }
}

///|
async fn line(text : String) -> Unit {
  @stdio.stdout.write(@utf8.encode((text + "\n")[:]))
}

///|
async fn diagnostic(text : String) -> Unit {
  @stdio.stderr.write(@utf8.encode(("moonscpi: " + text + "\n")[:]))
}

///|
async fn report(result : @scpi.Report, csv : Bool) -> Int32 {
  if csv {
    @stdio.stdout.write(@utf8.encode(result.to_csv()[:]))
    if result.failure is Some(message) {
      diagnostic(message)
    }
  } else {
    line(result.to_json().stringify())
  }
  result.status()
}

///|
async fn load_plan(path : String) -> @scpi.Plan {
  @scpi.Plan::parse(read_text(path, 131072)[:])
}

///|
async fn run(args : ArrayView[String]) -> Int32 {
  match args {
    [] | ["--help"] => {
      line(HELP)
      0
    }
    ["--version"] => {
      line("moonscpi " + VERSION)
      0
    }
    ["check", path] => {
      let plan = load_plan(path)
      line("valid plan: " + plan.requests().length().to_string() + " queries")
      0
    }
    ["check", path, "--json"] => {
      line(load_plan(path).describe_requests().stringify())
      0
    }
    ["probe", host, port, .. rest] => {
      let options = run_options(rest, false)
      probe_instrument(host, number(port, "port", 65535), options.timeout_ms)
    }
    ["job-run", job, "--catalog", catalog, "--output-dir", folder] =>
      run_job(job, catalog, folder)
    ["job-verify", folder, "--catalog", catalog] => verify_job(folder, catalog)
    ["job-start", job, "--catalog", catalog, "--workspace", folder, .. rest] =>
      start_recoverable_job(job, catalog, folder, job_workers(rest))
    ["job-resume", folder, "--catalog", catalog, .. rest] =>
      resume_recoverable_job(folder, catalog, job_workers(rest), None)
    ["job-retest", folder, group, board, "--catalog", catalog] =>
      resume_recoverable_job(folder, catalog, 1, Some((group, board)))
    ["job-snapshot", folder, "--catalog", catalog, "--output-dir", destination] =>
      snapshot_workbench(folder, catalog, destination)
    ["job-pack", folder, "--catalog", catalog, "--output", zip] =>
      pack_job_proof(folder, catalog, zip)
    ["job-verify-zip", zip, "--catalog", catalog] =>
      verify_job_zip(zip, catalog)
    ["job-compare", before, after, "--catalog", catalog] =>
      compare_jobs(before, after, catalog)
    ["job-trend", "--catalog", catalog, .. paths] => trend_jobs(paths, catalog)
    ["lab-pack", job, "--catalog", catalog, "--output-dir", folder] =>
      pack_lab(job, catalog, folder)
    ["lab-check", folder] => check_lab(folder)
    ["simulate", config] => simulate_instrument(config)
    ["demo", output] => reviewer_demo(output)
    ["demo-verify", folder] => verify_reviewer_demo(folder)
    ["demo-config", folder] => configuration_demo(folder)
    ["demo-bench", folder] => multi_bench_demo(folder)
    [
      "matrix-run"
      | "matrix-resume"
      | "matrix-retest-failed" as action,
      "--parallel",
      count,
      .. rest,
    ] => schedule_matrices(action, number(count, "parallel", 8), rest)
    ["matrix-trend", folder, "--baseline-sha256", pin, .. paths] =>
      matrix_trend(folder, pin, paths)
    ["endurance", plan, host, port, folder, cycles, interval, .. flags] =>
      endurance_init(
        plan,
        host,
        number(port, "port", 65535),
        folder,
        endurance_count(cycles, number(interval, "interval", 86400000)),
        number(interval, "interval", 86400000),
        flags,
      )
    ["endurance-resume" | "endurance-verify" as action, folder] =>
      endurance_run(folder, action == "endurance-verify")
    ["matrix-init", plan, layout, folder] => matrix_init(plan, layout, folder)
    [
      "matrix-record"
      | "matrix-retest" as action,
      folder,
      board,
      condition,
      round,
      "--confirm",
      confirmed,
      .. rest,
    ] =>
      matrix_record(
        folder,
        board,
        condition,
        number(round, "round", 8),
        confirmed,
        action == "matrix-retest",
        run_options(rest, false).timeout_ms,
      )
    ["matrix-status", folder] => matrix_status(folder)
    ["matrix-pack", folder, output] => matrix_pack(folder, output)
    ["matrix-verify", path] => matrix_verify(path)
    [
      "matrix-gate",
      before,
      after,
      "--baseline-sha256",
      digest,
      "--junit",
      junit,
    ] => matrix_gate(before, after, digest, junit)
    ["bench-check", path, layout] => {
      let plan = @scpi.BenchPlan::parse(read_text(path, 262144)[:])
      let bindings = plan.bind(read_text(layout, 65536)[:])
      let roles = plan.roles.mapi((index, role) => {
        Json::object(
          Map([
            ("role", Json(role.name)),
            ("host", Json(bindings[index].host)),
            ("port", Json(bindings[index].port)),
            ("plan", role.plan.describe_requests()),
          ]),
        )
      })
      line(
        Json::object(
          Map([
            ("name", Json(plan.name)),
            ("roles", Json::array(roles)),
            ("max_window_ms", Json(plan.max_window_ms)),
          ]),
        ).stringify(),
      )
      0
    }
    ["bench-run" | "bench-retest" as action, input, layout, output, .. rest] => {
      let options = run_options(rest, false)
      let previous = if action == "bench-retest" {
        Some(bench_read_proof(read_bytes(input, MAX_EVIDENCE_BYTES)))
      } else {
        None
      }
      let source = match previous {
        Some(proof) => proof.source
        None => read_bytes(input, 262144)
      }
      let evidence = run_bench_attempt(
        source,
        read_bytes(layout, 65536),
        output,
        options.timeout_ms,
        previous,
      )
      line(evidence.json().stringify())
      evidence.report.status
    }
    ["bench-verify", path] => bench_verify(path, None)
    ["bench-verify", path, "--previous", previous] =>
      bench_verify(path, Some(previous))
    ["bench-gate", before, after, "--baseline-sha256", digest, "--junit", junit] =>
      bench_gate(before, after, digest, junit)
    [
      "baseline-review",
      before,
      after,
      "--catalog",
      catalog,
      "--baseline-id",
      id,
    ] => {
      let review = review_baseline(before, after, catalog, id)
      line(review.result.stringify())
      0
    }
    [
      "baseline-promote",
      before,
      after,
      "--catalog",
      catalog,
      "--baseline-id",
      id,
      "--review-sha256",
      digest,
      "--new-id",
      new_id,
      "--approved-by",
      reviewer,
      "--reason",
      reason,
      "--output-dir",
      folder,
    ] =>
      review_baseline(before, after, catalog, id).promote(
        digest, new_id, reviewer, reason, folder,
      )
    ["batch", plan_path, batch_path, folder, .. rest] => {
      guard !folder.trim().is_empty() && !folder.has_prefix("--") else {
        raise UsageError("batch requires a new output directory")
      }
      let options = run_options(rest, false)
      run_batch(plan_path, batch_path, folder, options.timeout_ms)
    }
    ["batch-replay", archive, folder] => replay_batch(archive, folder)
    ["batch-diff", baseline, current, folder] =>
      diff_batches(baseline, current, folder, None)
    ["batch-diff", baseline, current, folder, "--tolerances", path] =>
      diff_batches(baseline, current, folder, Some(path))
    ["bundle", baseline, current, file] =>
      pack_evidence(baseline, current, file, None)
    ["bundle", baseline, current, file, "--tolerances", path] =>
      pack_evidence(baseline, current, file, Some(path))
    ["bundle-verify", file] => verify_evidence(file, None)
    ["bundle-verify", file, "--extract", folder] =>
      verify_evidence(file, Some(folder))
    ["bundle-gate", file, "--baseline-sha256", fingerprint, "--junit", report] =>
      gate_evidence(file, Pinned(fingerprint), report)
    [
      "bundle-gate",
      file,
      "--catalog",
      path,
      "--board-model",
      board_model,
      "--hardware-revision",
      hardware_revision,
      "--junit",
      report,
    ] =>
      gate_evidence(
        file,
        Catalog({ path, board_model, hardware_revision, }),
        report,
      )
    ["run" | "capture" as action, path, host, port, .. rest] => {
      let options = run_options(rest, action == "run")
      let port = number(port, "port", 65535)
      let source = read_text(path, 131072)
      let plan = @scpi.Plan::parse(source[:])
      let archive = match options.output_dir {
        Some(folder) => Some(open_archive(folder, source))
        None => None
      }
      defer (if archive is Some(session) { session.directory.close() })
      let trace = @runner.capture(
        plan,
        host,
        port~,
        timeout_ms=options.timeout_ms,
      )
      if action == "capture" {
        line(trace.to_json().stringify())
        if trace.failure is Some(_) {
          1
        } else {
          0
        }
      } else {
        let result = plan.evaluate(trace)
        if archive is Some(session) {
          session.finish(
            trace,
            result,
            plan.requests().length(),
            options.timeout_ms,
          )
        }
        report(result, options.csv)
      }
    }
    ["replay", path, recorded, .. rest] if rest.is_empty() || rest == ["--csv"] => {
      let plan = load_plan(path)
      let trace = @scpi.Trace::parse(read_text(recorded, 12582912)[:])
      report(plan.evaluate(trace), !rest.is_empty())
    }
    _ => raise UsageError(HELP)
  }
}

///|
fn failure_message(error : Error) -> String {
  match error {
    UsageError(message)
    | @scpi.PlanError(message)
    | @scpi.FrameError(message)
    | GatePolicyError(message)
    | @scpi.TraceError(message)
    | @scpi.MeasurementError(message) => message
    _ => error.to_string()
  }
}

///|
async fn main {
  let status = run(@env.args()[1:]) catch {
    error => {
      diagnostic(failure_message(error))
      1
    }
  }
  if status != 0 {
    @env.exit(status)
  }
}
