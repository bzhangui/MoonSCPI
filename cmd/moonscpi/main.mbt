///|
const VERSION = "0.29.5"

///|
const HELP =
  #|moonscpi lot-confirm-status MODE SOURCES --runs ATTEMPTS
  #|moonscpi lot-confirm-resume MODE READY READY_PIN NEW_DIR SOURCES --runs ATTEMPTS
  #|moonscpi lot-confirm-close MODE NEW_DIR SOURCES --runs ATTEMPTS
  #|moonscpi lot-confirm-close-verify MODE REPORT_DIR SOURCES --runs ATTEMPTS
  #|  SOURCES: DIR PIN [RECOVERY PIN ...]   ATTEMPTS: CONFIRM PIN [RESUMED PIN ...]
  #|moonscpi lot-confirm-plan MODE DIR PIN [RECOVERY PIN ...]
  #|moonscpi lot-confirm-start MODE READY READY_PIN NEW_DIR DIR PIN [RECOVERY PIN ...]
  #|moonscpi lot-confirm-report MODE NEW_DIR CONFIRM PIN DIR PIN [RECOVERY PIN ...]
  #|moonscpi lot-confirm-verify MODE REPORT_DIR CONFIRM PIN DIR PIN [RECOVERY PIN ...]
  #|  MODE: review (REVIEW only) or alerts (REVIEW then WATCH)
  #|moonscpi lot-diagnose NEW_DIR DIR PIN [RECOVERY PIN ...]
  #|moonscpi lot-diagnose-verify RESULT_DIR DIR PIN [RECOVERY PIN ...]
  #|moonscpi lot-chain NEW_DIR DIR PIN [RECOVERY PIN ...]
  #|moonscpi lot-chain-verify RESULT_DIR DIR PIN [RECOVERY PIN ...]
  #|moonscpi lot-continue READY READY_PIN NEW_DIR DIR PIN [RECOVERY PIN ...]
  #|moonscpi lot-triage DIR CHECKPOINT NEW_DIR
  #|moonscpi lot-triage-verify DIR CHECKPOINT RESULT_DIR
  #|moonscpi lot-recover DIR CHECKPOINT READY READY_PIN NEW_DIR
  #|moonscpi lot-merge DIR CHECKPOINT RECOVERY RECOVERY_CHECKPOINT NEW_DIR
  #|moonscpi lot-merge-verify DIR CHECKPOINT RECOVERY RECOVERY_CHECKPOINT RESULT_DIR
  #|moonscpi lot-init READY READY_PIN PLAN PLAN_PIN TEMPLATE TEMPLATE_PIN NEW_DIR
  #|moonscpi lot-retest ROOT INDEX PIN READY READY_PIN NEW_DIR
  #|moonscpi lot-status DIR [CHECKPOINT]
  #|moonscpi lot-step DIR CHECKPOINT --confirm SLOT BOARD [--rounds N] [--timeout-ms N]
  #|moonscpi lot-finish DIR CHECKPOINT NEW_DIR
  #|moonscpi lot-verify DIR CHECKPOINT RESULT_DIR
  #|moonscpi retest-plan ROOT INDEX PIN NEW_KIT
  #|moonscpi retest-check ROOT INDEX PIN KIT READY READY_PIN
  #|moonscpi retest-compare ROOT INDEX PIN NEXT_ROOT NEXT_INDEX NEXT_PIN NEW_DIR
  #|moonscpi retest-verify ROOT INDEX PIN NEXT_ROOT NEXT_INDEX NEXT_PIN RESULT_DIR
  #|moonscpi screen-order PLAN
  #|moonscpi screen-next ROOT PLAN PLAN_SHA256
  #|moonscpi screen-index ROOT PLAN NEW_INDEX
  #|moonscpi screen-run ROOT INDEX SHA256 NEW_DIR
  #|moonscpi screen-verify ROOT INDEX SHA256 RESULT_DIR
  #|moonscpi series-init READY SHA256 RULES NEW_DIR
  #|moonscpi series-status DIR [CHECKPOINT]
  #|moonscpi series-resume DIR CHECKPOINT --confirm BOARD [--rounds N] [--timeout-ms N]
  #|moonscpi series-run READY SHA256 RULES NEW_DIR [--timeout-ms N]
  #|moonscpi series-verify DIR SHA256
  #|moonscpi series-rejudge DIR SHA256 NEW_RULES
  #|moonscpi bench-ready PLAN LAYOUT NEW_JSON [--timeout-ms N]
  #|moonscpi ready-verify JSON SHA256
  #|moonscpi ready-diff BEFORE SHA256 AFTER SHA256
  #|moonscpi ready-run JSON SHA256 NEW_ZIP [--timeout-ms N]
  #|moonscpi ready-confirm JSON SHA256 ZIP
  #|moonscpi instrument-list
  #|moonscpi instrument-probe ENDPOINT
  #|moonscpi instrument-check PLAN ENDPOINT
  #|moonscpi instrument-run PLAN ENDPOINT [--timeout-ms N] [--retries N]
  #|moonscpi endurance-endpoint PLAN ENDPOINT NEW_DIR CYCLES INTERVAL_MS [--virtual]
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
fn series_options(flags : ArrayView[String]) -> (Int32, Int32) raise UsageError {
  match flags {
    ["--rounds", n, .. rest] =>
      (number(n, "rounds", 128), run_options(rest, false).timeout_ms)
    _ => (128, run_options(flags, false).timeout_ms)
  }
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
    ["lot-confirm-status", mode, .. args] =>
      confirmation_trail(args, mode, Status)
    ["lot-confirm-resume", mode, ready, pin, target, .. args] =>
      confirmation_trail(args, mode, Resume(ready, pin, target))
    ["lot-confirm-close", mode, target, .. args] =>
      confirmation_trail(args, mode, Export(target, false))
    ["lot-confirm-close-verify", mode, target, .. args] =>
      confirmation_trail(args, mode, Export(target, true))
    ["lot-confirm-plan", mode, .. pairs] =>
      lot_confirmation(pairs, mode, Preview)
    ["lot-confirm-start", mode, ready, approved, target, .. pairs] =>
      lot_confirmation(pairs, mode, Start(ready, approved, target))
    ["lot-confirm-report", mode, target, folder, pin, .. pairs] =>
      lot_confirmation(pairs, mode, Report(target, folder, pin, false))
    ["lot-confirm-verify", mode, target, folder, pin, .. pairs] =>
      lot_confirmation(pairs, mode, Report(target, folder, pin, true))
    ["lot-diagnose", target, .. pairs] =>
      lot_chain(pairs, target, diagnose=true)
    ["lot-diagnose-verify", target, .. pairs] =>
      lot_chain(pairs, target, diagnose=true, verify=true)
    ["lot-chain", target, .. pairs] => lot_chain(pairs, target)
    ["lot-chain-verify", target, .. pairs] =>
      lot_chain(pairs, target, verify=true)
    ["lot-continue", ready, approved, target, .. pairs] =>
      lot_chain(pairs, target, precheck=Some((ready, approved)))
    ["lot-triage", root, pin, target] => lot_triage(root, pin, target, false)
    ["lot-triage-verify", root, pin, target] =>
      lot_triage(root, pin, target, true)
    ["lot-recover", root, pin, ready, approved, target] =>
      lot_recover(root, pin, ready, approved, target)
    ["lot-merge", root, pin, folder, token, target] =>
      lot_merge(root, pin, folder, token, target, false)
    ["lot-merge-verify", root, pin, folder, token, target] =>
      lot_merge(root, pin, folder, token, target, true)
    ["lot-init", ready, approved, plan, digest, rules, pin, root] =>
      create_lot(
        root,
        pinned_lot_file(ready, approved, 8388608),
        pinned_lot_file(plan, digest, 65536),
        pinned_lot_file(rules, pin, 65536),
        0.0,
      )
    ["lot-retest", root, index, pin, ready, approved, target] =>
      lot_retest(root, index, pin, ready, approved, target)
    ["lot-status", root] => lot_status(root, None)
    ["lot-status", root, pin] => lot_status(root, Some(pin))
    ["lot-step", root, pin, "--confirm", slot, board, .. flags] => {
      let (count, timeout) = series_options(flags)
      lot_step(root, pin, slot, board, count, timeout)
    }
    ["lot-finish", root, pin, target] => lot_finish(root, pin, target, false)
    ["lot-verify", root, pin, target] => lot_finish(root, pin, target, true)
    ["retest-plan", root, index, pin, kit] =>
      retest_plan(root, index, pin, kit, None)
    ["retest-check", root, index, pin, kit, ready, approved] =>
      retest_plan(root, index, pin, kit, Some((ready, approved)))
    ["retest-compare", root, index, pin, folder, file, digest, target] =>
      retest_compare(root, index, pin, folder, file, digest, target, false)
    ["retest-verify", root, index, pin, folder, file, digest, target] =>
      retest_compare(root, index, pin, folder, file, digest, target, true)
    ["screen-order", file] => screen_order(file)
    ["screen-next", root, file, pin] => screen_next(root, file, pin)
    ["screen-index", root, plan, target] => screen_index(root, plan, target)
    ["screen-run", root, index, pin, result] =>
      screen_run(root, index, pin, result, false)
    ["screen-verify", root, index, pin, result] =>
      screen_run(root, index, pin, result, true)
    ["series-init", file, pin, rules, folder] =>
      series_run(file, pin, rules, folder, 3000, init=true)
    ["series-status", folder] => series_status(folder, None)
    ["series-status", folder, pin] => series_status(folder, Some(pin))
    ["series-resume", folder, pin, "--confirm", board, .. flags] => {
      let (count, timeout) = series_options(flags)
      series_resume(folder, pin, board, count, timeout)
    }
    ["series-run", file, pin, rules, folder, .. flags] =>
      series_run(file, pin, rules, folder, run_options(flags, false).timeout_ms)
    ["series-verify", folder, pin] => series_verify(folder, pin, None)
    ["series-rejudge", folder, pin, rules] =>
      series_verify(folder, pin, Some(rules))
    ["bench-ready", file, layout, output, .. flags] =>
      bench_ready(file, layout, output, run_options(flags, false).timeout_ms)
    ["ready-verify", file, pin] => {
      let a = load_ready(file, pin)
      line(a.summary().stringify())
      if a.ok() {
        0
      } else {
        1
      }
    }
    ["ready-diff", file, pin, other, second] =>
      ready_diff(load_ready(file, pin), load_ready(other, second))
    ["ready-confirm", file, pin, path] =>
      ready_confirm(load_ready(file, pin), path)
    ["ready-run", file, pin, output, .. flags] => {
      let a = load_ready(file, pin)
      a.require_approval()
      let proof = run_bench_attempt(
        @utf8.encode(a.source[:]),
        @utf8.encode(a.layout[:]),
        output,
        run_options(flags, false).timeout_ms,
        None,
        approved=a.results,
      )
      line(
        Json::object(
          Map([
            ("baseline_sha256", Json(a.digest)),
            ("acquisition", proof.json()),
          ]),
        ).stringify(),
      )
      proof.report.status
    }
    ["instrument-list"] => {
      line(@scpi.instrument_list().stringify())
      0
    }
    ["instrument-probe", file] => {
      let ep = @scpi.Endpoint::parse(read_text(file, 65536)[:])
      let id = @runner.identify(
        ep.host,
        port=ep.port,
        timeout_ms=3000,
        endpoint=ep,
      )
      line(
        Json::object(
          Map([("idn", Json(id)), ("transport", Json(ep.transport))]),
        ).stringify(),
      )
      0
    }
    ["instrument-check" | "instrument-run" as action, path, file, .. rest] => {
      let plan = load_plan(path)
      let ep = @scpi.Endpoint::parse(read_text(file, 65536)[:])
      plan.check_endpoint(ep)
      if action == "instrument-check" {
        guard rest.is_empty() else { raise UsageError("unexpected options") }
        line(plan.describe_requests().stringify())
        return 0
      }
      let (timeout, retries) = match rest {
        [] => (3000, 0)
        ["--timeout-ms", n] => (number(n, "timeout", 60000), 0)
        ["--retries", n] => (3000, number(n, "retries", 2))
        ["--timeout-ms", n, "--retries", r] =>
          (number(n, "timeout", 60000), number(r, "retries", 2))
        _ => raise UsageError("invalid instrument-run options")
      }
      let (trace, attempts) = @runner.acquire(
        plan,
        ep,
        timeout_ms=timeout,
        retries~,
      )
      let report = plan.evaluate(trace)
      line(
        Json::object(
          Map([
            ("transport", Json(ep.transport)),
            ("report", report.to_json()),
            ("trace", trace.to_json()),
            ("attempts", Json::array(attempts)),
          ]),
        ).stringify(),
      )
      report.status()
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
    ["endurance-endpoint", plan, file, folder, cycles, interval, .. flags] => {
      let source = read_text(file, 65536)
      let ep = @scpi.Endpoint::parse(source[:])
      let ms = number(interval, "interval", 86400000)
      endurance_init(
        plan,
        ep.host,
        ep.port,
        folder,
        endurance_count(cycles, ms),
        ms,
        flags,
        endpoint=source,
      )
    }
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
            ("transport", Json(bindings[index].endpoint.transport)),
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
          ignore(
            session.finish(
              trace,
              result,
              plan.requests().length(),
              options.timeout_ms,
            ),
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
