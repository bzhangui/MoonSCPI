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
  BoardResult::from_report(board.id, report)
}

///|
fn BoardResult::from_report(id : String, report : @scpi.Report) -> BoardResult {
  let mut out_of_range = 0
  for row in report.readings {
    if !row.passed {
      out_of_range += 1
    }
  }
  {
    id,
    archive: "board-" + id,
    identity: report.identity,
    status: report.status(),
    failure: report.failure,
    readings: report.readings.length(),
    out_of_range,
  }
}

///|
async fn open_batch_output(
  folder : String,
  plan_source : String,
  batch_source : String,
) -> @fs.Directory {
  let directory = new_output_directory(folder)
  errdefer directory.close()
  write_artifact(directory, "plan.json", plan_source)
  write_artifact(directory, "batch.json", batch_source)
  directory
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
  let directory = open_batch_output(folder, plan_source, batch_source)
  defer directory.close()
  let started = @env.now()
  let results = []
  for board in batch.boards {
    results.push(measure_board(plan, plan_source, board, folder, timeout_ms))
  }
  finish_batch(
    directory,
    folder,
    batch.name,
    results,
    started,
    timeout_ms,
    "capture",
  )
}

///|
async fn finish_batch(
  directory : @fs.Directory,
  folder : String,
  name : String,
  results : Array[BoardResult],
  started : UInt64,
  timeout_ms : Int32,
  mode : String,
) -> Int32 {
  let (status, summary) = write_batch_result(
    directory, folder, name, results, started, timeout_ms, mode,
  )
  line(summary.stringify())
  status
}

///|
async fn write_batch_result(
  directory : @fs.Directory,
  folder : String,
  name : String,
  results : Array[BoardResult],
  started : UInt64,
  timeout_ms : Int32,
  mode : String,
) -> (Int32, Json) {
  let (status, failures, errors) = summarize(results)
  let summary = batch_summary(
    name, results, status, failures, errors, started, timeout_ms, mode,
  )
  write_artifact(directory, "junit.xml", junit_report(name, results))
  // A batch is complete when every board archive and the JUnit report are present.
  publish_manifest(directory, folder, "summary.json", summary)
  (status, summary)
}
