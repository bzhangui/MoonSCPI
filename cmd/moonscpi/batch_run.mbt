///|
struct BoardResult {
  id : String
  archive : String
  identity : String?
  status : Int32
  failure : String?
  readings : Int32
  out_of_range : Int32
}

///|
async fn measure_board(
  plan : @scpi.Plan,
  plan_source : String,
  board : @scpi.Board,
  folder : String,
  timeout_ms : Int32,
) -> BoardResult {
  let archive = "board-" + board.id
  let session = open_archive(folder + "/" + archive, plan_source)
  defer session.directory.close()
  let trace = @runner.capture(plan, board.host, port=board.port, timeout_ms~)
  let report = plan.evaluate(trace)
  session.finish(trace, report, plan.requests().length(), timeout_ms)
  let mut out_of_range = 0
  for row in report.readings {
    if !row.passed {
      out_of_range += 1
    }
  }
  {
    id: board.id,
    archive,
    identity: report.identity,
    status: report.status(),
    failure: report.failure,
    readings: report.readings.length(),
    out_of_range,
  }
}

///|
async fn run_batch(
  plan_path : String,
  batch_path : String,
  folder : String,
  timeout_ms : Int32,
) -> Int32 {
  let plan_source = read_text(plan_path, 131072)
  let batch_source = read_text(batch_path, 65536)
  let plan = @scpi.Plan::parse(plan_source[:])
  let batch = @scpi.Batch::parse(batch_source[:])
  let directory = new_output_directory(folder)
  defer directory.close()
  write_artifact(directory, "plan.json", plan_source)
  write_artifact(directory, "batch.json", batch_source)
  let started = @env.now()
  let results = []
  for board in batch.boards {
    results.push(measure_board(plan, plan_source, board, folder, timeout_ms))
  }
  let (status, failures, errors) = summarize(results)
  let summary = batch_summary(
    batch.name,
    results,
    status,
    failures,
    errors,
    started,
    timeout_ms,
  )
  write_artifact(
    directory,
    "junit.xml",
    junit_report(batch.name, results, failures, errors),
  )
  // A batch is complete when every board archive and the JUnit report are present.
  publish_manifest(directory, folder, "summary.json", summary)
  line(summary.stringify())
  status
}
