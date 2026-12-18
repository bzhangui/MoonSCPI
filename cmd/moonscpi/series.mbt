///|
/// Read one archive at a time. Retain only metric values and digests across rounds.
struct SeriesRun {
  baseline : ReadyProof
  policy : @scpi.SeriesPolicy
  rules_hash : String
  values : Map[String, Array[Double]]
  records : Array[Json]
  failures : Array[Json]
  sessions : Array[Json]
  mut blocked : Bool
}

///|
fn SeriesRun::new(a : ReadyProof, rules : Bytes) -> SeriesRun raise {
  a.require_approval()
  let policy = a.plan.series_policy(@utf8.decode(rules[:], ignore_bom=true)[:])
  {
    baseline: a,
    policy,
    rules_hash: sha256(rules[:]),
    values: Map([]),
    records: [],
    failures: [],
    sessions: [],
    blocked: false,
  }
}

///|
fn SeriesRun::add(
  self : SeriesRun,
  proof : BenchProof,
  parent : String?,
) -> Unit raise {
  let index = self.records.length() + 1
  guard !self.blocked &&
    proof.number == index &&
    proof.parent == parent &&
    proof.source == @utf8.encode(self.baseline.source[:]) &&
    proof.layout == @utf8.encode(self.baseline.layout[:]) else {
    raise UsageError(
      "series chain or plan mismatch at round " + index.to_string(),
    )
  }
  let status = proof.report.status
  self.blocked = status == 1
  if !self.blocked {
    self.baseline.check_acquisition(proof)
  }
  if status != 0 {
    self.failures.push(Json(index))
  }
  let readings = Map([])
  for m in proof.report.measurements {
    if !self.blocked {
      guard m.value_mv is Some(v) else {
        raise UsageError("missing series value")
      }
      if !self.values.contains(m.name) {
        self.values[m.name] = []
      }
      self.values[m.name].push(v)
    }
    readings[m.name] = m.value_mv.map(v => Json(v)).unwrap_or(Json::null())
  }
  let errors = Map([])
  for c in proof.captures {
    if c.trace.failure is Some(reason) {
      errors[c.role] = Json(reason)
    }
  }
  self.records.push(
    Json::object(
      Map([
        ("round", Json(index)),
        ("sha256", Json(proof.digest)),
        ("status", Json(status)),
        ("values_mv", Json::object(readings)),
        ("errors", Json::object(errors)),
      ]),
    ),
  )
}

///|
fn SeriesRun::summary(self : SeriesRun) -> (Int32, Json) raise {
  let (pass, metrics) = if self.blocked {
    (false, Json::null())
  } else {
    self.policy.judge(self.values)
  }
  let status = if self.blocked {
    1
  } else if !pass || !self.failures.is_empty() {
    2
  } else {
    0
  }
  let fields = Map([
    ("format", Json("moonscpi-series-report-v1")),
    ("board", Json(self.policy.board)),
    ("status", Json(status)),
    ("planned", Json(self.policy.rounds)),
    ("attempted", Json(self.records.length())),
    ("baseline_sha256", Json(self.baseline.digest)),
    ("rules_sha256", Json(self.rules_hash)),
    ("failed_rounds", Json::array(self.failures)),
    ("metrics", metrics),
    ("rounds", Json::array(self.records)),
  ])
  if !self.sessions.is_empty() {
    fields["format"] = Json("moonscpi-series-report-v2")
    fields["sessions"] = Json::array(self.sessions)
    fields["session_rounds"] = self.segment_counts()
  }
  (status, Json::object(fields))
}

///|
fn series_output(digest : String, report : Json) -> String {
  Json::object(Map([("sha256", Json(digest)), ("report", report)])).stringify()
}

///|
async fn series_run(
  file : String,
  pin : String,
  rules_path : String,
  folder : String,
  timeout : Int32,
  init~ : Bool = false,
) -> Int32 {
  let ready = read_bytes(file, 8388608)
  guard sha256(ready[:]) == pin else {
    raise UsageError("readiness SHA-256 mismatch")
  }
  let a = parse_ready(ready)
  let rules = read_bytes(rules_path, 65536)
  let series = SeriesRun::new(a, rules)
  let dir = new_output_directory(folder)
  defer dir.close()
  let lock = lock_workbench(folder, create=true)
  defer lock.close()
  write_file_atomically(folder + "/ready.json", ready)
  write_file_atomically(folder + "/rules.json", rules)
  let work = SeriesWork::new(folder, series)
  if init {
    line(work.progress(false).stringify())
    return 0
  }
  work.advance(128, timeout)
}

///|
async fn verified_series(
  folder : String,
  pin : String,
) -> (SeriesRun, Int32, Json) {
  let raw = read_bytes(folder + "/report.json", 16777216)
  guard sha256(raw[:]) == pin else {
    raise UsageError("series SHA-256 mismatch")
  }
  let work = load_series(folder, legacy=true)
  let series = work.series
  guard work.terminal() else { raise UsageError("incomplete series evidence") }
  let (status, report) = series.summary()
  guard json_bytes(report) == raw else {
    raise UsageError("recomputed series report mismatch")
  }
  (series, status, report)
}

///|
async fn series_verify(
  folder : String,
  pin : String,
  rejudge : String?,
) -> Int32 {
  let (series, status, report) = verified_series(folder, pin)
  if rejudge is Some(path) {
    guard !series.blocked else {
      raise UsageError("incomplete series cannot be rejudged")
    }
    let fresh = SeriesRun::new(series.baseline, read_bytes(path, 65536))
    guard series.policy.same_run(fresh.policy) else {
      raise UsageError("only series thresholds may change")
    }
    let adjusted : SeriesRun = {
      ..series,
      policy: fresh.policy,
      rules_hash: fresh.rules_hash,
    }
    let (result, updated) = adjusted.summary()
    line(
      Json::object(
        Map([
          ("original_sha256", Json(pin)),
          ("original_status", Json(status)),
          ("rejudged", updated),
        ]),
      ).stringify(),
    )
    return result
  }
  line(series_output(pin, report))
  status
}
