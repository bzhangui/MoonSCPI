///|
fn combine_verdict(a : Int32, b : Int32) -> Int32 {
  if a == 1 || b == 1 {
    1
  } else if a == 2 || b == 2 {
    2
  } else {
    0
  }
}

///|
async fn schedule_station(
  folder : String,
  action : String,
  confirmation : (String, String)?,
  stop : Bool,
) -> (Int32, Json) {
  let lock = lock_workbench(folder, create=false)
  defer lock.close()
  let run = matrix_workspace(folder)
  if confirmation is None {
    let bindings = run.plan.points[0].plan.bind(
      @utf8.decode(run.layout[:], ignore_bom=true)[:],
    )
    guard bindings.iter().all(b => b.host == "127.0.0.1" || b.host == "::1") else {
      raise UsageError("automatic fixture change requires loopback simulators")
    }
  } else if confirmation is Some((board, condition)) &&
    run.plan.find(board, condition, 1) is None {
    raise UsageError("unknown confirmed board or condition")
  }
  let retry = action == "matrix-retest-failed"
  let mut captured = 0
  let mut paused = false
  for index, point in run.plan.points {
    if confirmation is Some(selection) &&
      selection != (point.board.id, point.condition) {
      continue
    }
    if @fs.exists((folder + "/PAUSE")[:]) {
      paused = true
      break
    }
    let previous = run.history[index].last()
    if retry {
      guard previous is Some(old) && old.report.status != 0 else { continue }
    } else if previous is Some(_) {
      continue
    }
    let proof = capture_point(run, folder, index, retry, 3000)
    captured += 1
    if stop && proof.report.status != 0 {
      break
    }
  }
  let summary = run.plan.summarize(run.reports())
  let status = if paused { 1 } else { summary.status }
  (
    status,
    Json::object(
      Map([
        ("workspace", Json(folder)),
        ("captured", Json(captured)),
        ("paused", Json(paused)),
        ("missing", Json(summary.missing)),
        ("failed", Json(summary.failed)),
        ("blocked", Json(summary.blocked)),
        ("status", Json(status)),
      ]),
    ),
  )
}

///|
async fn schedule_matrices(
  action : String,
  parallel : Int32,
  args : ArrayView[String],
) -> Int32 {
  let (confirmation, rest) = match args {
    ["--simulated", .. paths] => (None, paths)
    ["--confirm", board, condition, .. paths] =>
      (Some((board, condition)), paths)
    _ => raise UsageError("expected --confirm BOARD CONDITION or --simulated")
  }
  let stop = rest.get(0) == Some("--stop-on-error")
  let paths = if stop { rest[1:] } else { rest }
  guard paths.length() >= 1 && paths.length() <= 32 else {
    raise UsageError("expected 1..32 workspaces")
  }
  let seen = Map([])
  for path in paths {
    guard !seen.contains(path.to_lower()) else {
      raise UsageError("duplicate workspace")
    }
    seen[path.to_lower()] = true
  }
  let rows = []
  let mut status = 0
  for start = 0; start < paths.length(); start = start + parallel {
    let tasks : Array[async () -> (Int32, Json)] = []
    for index in start..<(start + parallel) {
      if index >= paths.length() {
        break
      }
      let folder = paths[index]
      tasks.push(async fn() {
        schedule_station(folder, action, confirmation, stop) catch {
          error if @aio.is_being_cancelled() => raise error
          error =>
            (
              1,
              Json::object(
                Map([
                  ("workspace", Json(folder)),
                  ("status", Json(1)),
                  ("error", Json(failure_message(error))),
                ]),
              ),
            )
        }
      })
    }
    for result in @aio.all(tasks[:]) {
      status = combine_verdict(status, result.0)
      rows.push(result.1)
    }
  }
  line(Json::array(rows).stringify())
  status
}
