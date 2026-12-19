///|
fn SeriesRun::segment_counts(self : SeriesRun) -> Json raise {
  let starts = self.sessions.map(item => {
    guard item is Object(fields) &&
      fields.get("first_round") is Some(Number(n, repr=_)) else {
      raise UsageError("invalid session")
    }
    n.to_int()
  })
  let counts = @scpi.series_segments(
    self.policy.rounds,
    self.records.length(),
    starts[:],
    blocked=self.blocked,
  )
  Json::array(counts.map(n => Json(n)))
}

///|
/// Derive progress exclusively from committed ZIP files, never from a mutable counter.
struct SeriesWork {
  folder : String
  series : SeriesRun
  digests : Array[String]
  mut previous : BenchProof?
}

///|
fn SeriesWork::new(folder : String, series : SeriesRun) -> SeriesWork {
  { folder, series, digests: [], previous: None, }
}

///|
fn SeriesWork::terminal(self : SeriesWork) -> Bool {
  self.series.blocked || self.digests.length() == self.series.policy.rounds
}

///|
fn SeriesWork::checkpoint(self : SeriesWork, count : Int32) -> String {
  let value = Json::array([
    Json("moonscpi-checkpoint-v1"),
    Json(self.series.baseline.digest),
    Json(self.series.rules_hash),
    Json(count),
    Json(if count == 0 { "" } else { self.digests[count - 1] }),
    Json::array(self.series.sessions),
  ])
  sha256(json_bytes(value)[:])
}

///|
fn SeriesWork::progress(self : SeriesWork, paused : Bool) -> Json raise {
  let s = self.series
  let n = self.digests.length()
  Json::object(
    Map([
      ("board", Json(s.policy.board)),
      ("planned", Json(s.policy.rounds)),
      ("completed_archives", Json(n)),
      ("failed_rounds", Json::array(s.failures)),
      ("baseline_sha256", Json(s.baseline.digest)),
      ("rules_sha256", Json(s.rules_hash)),
      ("sessions", Json::array(s.sessions)),
      ("session_rounds", self.series.segment_counts()),
      ("checkpoint", Json(self.checkpoint(n))),
      ("paused", Json(paused)),
      ("blocked", Json(s.blocked)),
      ("next_round", if self.terminal() { Json::null() } else { Json(n + 1) }),
    ]),
  )
}

///|
fn SeriesWork::accept(self : SeriesWork, proof : BenchProof) -> Unit raise {
  self.series.add(proof, self.previous.map(p => p.digest))
  self.digests.push(proof.digest)
  self.previous = Some(proof)
}

///|
fn session_path(folder : String, index : Int32) -> String {
  folder + "/session-" + index.to_string() + ".json"
}

///|
fn round_path(folder : String, index : Int32) -> String {
  folder + "/round-" + index.to_string() + ".zip"
}

///|
/// Each session commits to the setup, all earlier sessions and the last ZIP hash.
/// Repeated first_round is legal if a process exited before its first ZIP commit.
async fn load_series(folder : String, legacy~ : Bool = false) -> SeriesWork {
  let a = parse_ready(read_bytes(folder + "/ready.json", 8388608))
  let work = SeriesWork::new(
    folder,
    SeriesRun::new(a, read_bytes(folder + "/rules.json", 65536)),
  )
  let files = @fs.readdir(folder[:])
  let rounds = files
    .filter(f => f.has_prefix("round-") && f.has_suffix(".zip"))
    .length()
  let sessions = files
    .filter(f => f.has_prefix("session-") && f.has_suffix(".json"))
    .length()
  guard rounds <= work.series.policy.rounds &&
    sessions <= 256 &&
    (rounds == 0 || sessions > 0 || legacy) else {
    raise UsageError("invalid series archive or session count")
  }
  for i in 0..<rounds {
    let path = round_path(folder, i + 1)
    guard @fs.exists(path[:]) else { raise UsageError("series round gap") }
    work.accept(bench_read_proof(read_bytes(path, MAX_EVIDENCE_BYTES)))
  }
  let mut first = 1
  for i in 0..<sessions {
    let raw = read_bytes(session_path(folder, i + 1), 2048)
    let item = @json.parse(@utf8.decode(raw[:])[:], reject_duplicate_keys=true)
    let fields = job_fields(
      item,
      ["first_round", "started_unix_ms", "checkpoint"],
      "series session",
    )
    guard fields["first_round"] is Number(n, repr=_) &&
      n >= first.to_double() &&
      (i > 0 || n == 1.0) &&
      n <= (rounds + 1).to_double() &&
      n <= work.series.policy.rounds.to_double() &&
      n.to_int().to_double() == n &&
      (!work.series.blocked || n <= rounds.to_double()) &&
      fields["started_unix_ms"] is Number(ms, repr=_) &&
      ms > 0 &&
      ms.is_finite() &&
      fields["checkpoint"] == Json(work.checkpoint(n.to_int() - 1)) &&
      json_bytes(item) == raw else {
      raise UsageError("recomputed series session mismatch")
    }
    first = n.to_int()
    work.series.sessions.push(item)
  }
  work
}

///|
/// A killed writer may leave a partial file. Preserve it for diagnosis, never parse it.
async fn preserve_partial(path : String, session : Int32) -> Unit {
  let partial = path + ".part"
  if @fs.exists(partial[:]) {
    guard @fs.kind(partial[:], follow_symlink=false) is Regular else {
      raise UsageError("invalid series partial file")
    }
    @fs.rename(
      partial[:],
      (partial + ".interrupted-" + session.to_string())[:],
      replace=false,
    )
  }
}

///|
async fn SeriesWork::advance(
  self : SeriesWork,
  count : Int32,
  timeout : Int32,
  quiet~ : Bool = false,
) -> Int32 {
  let s = self.series
  let start = self.digests.length()
  let session = s.sessions.length() + 1
  let report_path = self.folder + "/report.json"
  if @fs.exists(report_path[:]) {
    raise UsageError("series already finalized")
  }
  for i in start..<s.policy.rounds {
    if s.blocked {
      break
    }
    if i > 0 && s.policy.interval_ms > 0 && i - start < count {
      let mut delay = s.policy.interval_ms
      while delay > 0 && !@fs.exists((self.folder + "/PAUSE")[:]) {
        let step = if delay > 200 { 200 } else { delay }
        @aio.sleep(step)
        delay -= step
      }
    }
    if i - start >= count || @fs.exists((self.folder + "/PAUSE")[:]) {
      if !quiet {
        line(self.progress(true).stringify())
      }
      return 3
    }
    if i == start {
      guard session <= 256 else {
        raise UsageError("series session limit exceeded")
      }
      let record = Json::object(
        Map([
          ("first_round", Json(i + 1)),
          ("started_unix_ms", Json(@env.now().to_double())),
          ("checkpoint", Json(self.checkpoint(start))),
        ]),
      )
      let path = session_path(self.folder, session)
      preserve_partial(path, session)
      write_file_atomically(path, json_bytes(record))
      s.sessions.push(record)
    }
    let path = round_path(self.folder, i + 1)
    preserve_partial(path, session)
    let proof = run_bench_attempt(
      @utf8.encode(s.baseline.source[:]),
      @utf8.encode(s.baseline.layout[:]),
      path,
      timeout,
      self.previous,
      approved=s.baseline.results,
    )
    self.accept(proof)
  }
  let (status, report) = s.summary()
  let raw = json_bytes(report)
  preserve_partial(report_path, session)
  write_file_atomically(report_path, raw)
  if !quiet {
    line(series_output(sha256(raw[:]), report))
  }
  status
}

///|
async fn series_resume(
  folder : String,
  pin : String,
  board : String,
  count : Int32,
  timeout : Int32,
) -> Int32 {
  let lock = lock_workbench(folder, create=false)
  defer lock.close()
  let work = load_series(folder)
  guard work.checkpoint(work.digests.length()) == pin else {
    raise UsageError("stale series checkpoint")
  }
  guard board == work.series.policy.board else {
    raise UsageError("series board mismatch")
  }
  work.advance(count, timeout)
}

///|
async fn series_status(folder : String, pin : String?) -> Int32 {
  let lock = lock_workbench(folder, create=false)
  defer lock.close()
  let work = load_series(folder)
  if pin is Some(expected) && expected != work.checkpoint(work.digests.length()) {
    raise UsageError("stale series checkpoint")
  }
  let path = folder + "/report.json"
  let finalized = @fs.exists(path[:])
  let state = work.progress(@fs.exists((folder + "/PAUSE")[:]))
  guard state is Object(fields) else {
    raise UsageError("invalid series progress")
  }
  fields["finalized"] = Json(finalized)
  if finalized {
    guard work.terminal() else {
      raise UsageError("incomplete finalized series")
    }
    let (status, report) = work.series.summary()
    let raw = read_bytes(path, 16777216)
    guard json_bytes(report) == raw else {
      raise UsageError("recomputed series report mismatch")
    }
    fields["report_sha256"] = Json(sha256(raw[:]))
    fields["status"] = Json(status)
  }
  line(state.stringify())
  0
}
