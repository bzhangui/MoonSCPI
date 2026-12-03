///|
struct RunArchive {
  path : String
  directory : @fs.Directory
  started_unix_ms : UInt64
}

///|
async fn write_artifact(
  directory : @fs.Directory,
  name : String,
  text : String,
) -> Unit {
  let file = directory.open(
    name[:],
    mode=WriteOnly,
    create_mode=CreateNew,
    permission=0o600,
  )
  defer file.close()
  file.write(@utf8.encode(text[:]))
}

///|
async fn open_archive(path : String, plan : String) -> RunArchive {
  @fs.mkdir(path[:], permission=0o700) catch {
    error =>
      raise UsageError(
        "cannot create a new output directory " +
        path +
        ": " +
        error.to_string(),
      )
  }
  let directory = @fs.opendir(path[:])
  errdefer directory.close()
  write_artifact(directory, "plan.json", plan)
  { path, directory, started_unix_ms: @env.now(), }
}

///|
async fn RunArchive::finish(
  self : RunArchive,
  trace : @scpi.Trace,
  report : @scpi.Report,
  planned : Int32,
  timeout_ms : Int32,
) -> Unit {
  let json = report.to_json()
  write_artifact(
    self.directory,
    "trace.json",
    trace.to_json().stringify() + "\n",
  )
  write_artifact(self.directory, "report.json", json.stringify() + "\n")
  write_artifact(self.directory, "report.csv", report.to_csv())
  let manifest = Json::object(
    Map([
      ("format", Json("moonscpi-session-v1")),
      ("tool_version", Json(VERSION)),
      ("started_unix_ms", Json(self.started_unix_ms.to_double())),
      ("finished_unix_ms", Json(@env.now().to_double())),
      (
        "identity",
        report.identity.map(value => Json(value)).unwrap_or(Json::null()),
      ),
      ("status", Json(report.status())),
      (
        "failure",
        report.failure.map(value => Json(value)).unwrap_or(Json::null()),
      ),
      ("timeout_ms", Json(timeout_ms)),
      ("queries_planned", Json(planned)),
      ("responses_recorded", Json(trace.exchanges.length())),
    ]),
  )
  // A complete manifest is the marker that all evidence files were written.
  write_artifact(
    self.directory,
    ".session.json.part",
    manifest.stringify() + "\n",
  )
  @fs.rename(
    (self.path + "/.session.json.part")[:],
    (self.path + "/session.json")[:],
    replace=false,
  )
}
