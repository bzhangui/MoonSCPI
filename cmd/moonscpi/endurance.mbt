///|
fn endurance_count(input : String, interval : Int32) -> Int32 raise UsageError {
  if input.has_suffix("s") {
    let seconds = number(
      input[:input.length() - 1].to_owned(),
      "seconds",
      31536000,
    )
    let count = (seconds.to_int64() * 1000L + interval.to_int64() - 1L) /
      interval.to_int64()
    guard count <= 1000000L else {
      raise UsageError("duration exceeds cycle limit")
    }
    return count.to_int()
  }
  number(input, "cycles", 1000000)
}

///|
async fn endurance_init(
  path : String,
  host : String,
  port : Int32,
  folder : String,
  cycles : Int32,
  interval : Int32,
  flags : ArrayView[String],
  endpoint~ : String = "",
) -> Int32 {
  let ep = if endpoint.is_empty() {
    @scpi.Endpoint::tcp(host, port)
  } else {
    @scpi.Endpoint::parse(endpoint[:])
  }
  let simulated = match flags {
    [] => false
    ["--virtual"] if ep.simulated() => true
    _ => raise UsageError("virtual time requires a loopback simulator")
  }
  guard @scpi.valid_endpoint(host, port) else {
    raise UsageError("invalid endurance endpoint")
  }
  let source = read_text(path, 262144)
  ignore(@scpi.Plan::parse(source[:]))
  let config = Json::object(
    Map([
      ("plan", Json(source)),
      (
        "host",
        if endpoint.is_empty() {
          Json(host)
        } else {
          @json.parse(endpoint[:], reject_duplicate_keys=true)
        },
      ),
      ("port", Json(port.to_string())),
      ("cycles", Json(cycles.to_string())),
      ("interval", Json(interval.to_string())),
      ("virtual", Json(simulated)),
    ]),
  )
  let dir = new_output_directory(folder)
  defer dir.close()
  write_artifact(dir, "endurance.json", config.stringify())
  lock_workbench(folder, create=true).close()
  endurance_run(folder, false)
}

///|
async fn endurance_run(folder : String, verify : Bool) -> Int32 {
  let lock = lock_workbench(folder, create=false)
  defer lock.close()
  let config = read_bytes(folder + "/endurance.json", 2097152)
  let fields = job_fields(
    @json.parse(@utf8.decode(config[:])[:], reject_duplicate_keys=true),
    ["plan", "host", "port", "cycles", "interval", "virtual"],
    "endurance",
  )
  guard fields["plan"] is String(source) &&
    (fields["virtual"] == Json(true) || fields["virtual"] == Json(false)) else {
    raise UsageError("invalid plan")
  }
  let simulated = fields["virtual"] == Json(true)
  let plan = @scpi.Plan::parse(source[:])
  let port = number(job_text(fields, "port", "endurance"), "port", 65535)
  let cycles = number(
    job_text(fields, "cycles", "endurance"),
    "cycles",
    1000000,
  )
  let interval = number(
    job_text(fields, "interval", "endurance"),
    "interval",
    86400000,
  )
  let ep = if fields["host"] is Object(_) {
    @scpi.Endpoint::parse(fields["host"].stringify()[:])
  } else {
    let host = job_text(fields, "host", "endurance")
    @scpi.Endpoint::tcp(host, port)
  }
  guard !simulated || ep.simulated() else {
    raise UsageError("invalid virtual endpoint")
  }
  let mut previous = sha256(config[:])
  let mut completed = 0
  let mut blocked = 0
  let mut failed = 0
  let mut longest = 0
  let mut streak = 0
  let mut first = None
  let mut last = None
  let mut stored = 0L
  let mut peak = 0
  let mut resumed = false
  for start = 0; start < cycles; start = start + 50 {
    let path = folder + "/segment-" + start.to_string() + ".json"
    let size = if cycles - start < 50 { cycles - start } else { 50 }
    let data = if @fs.exists(path[:]) {
      guard !resumed else {
        raise UsageError("gap in committed endurance segments")
      }
      read_bytes(path, 16777216)
    } else {
      guard !verify else {
        raise UsageError("missing endurance segment " + start.to_string())
      }
      if !resumed {
        for later = start + 50; later < cycles; later = later + 50 {
          guard !@fs.exists(
            (folder + "/segment-" + later.to_string() + ".json")[:],
          ) else {
            raise UsageError("missing earlier endurance segment")
          }
        }
        resumed = true
      }
      let traces = []
      let mut bytes = 0
      for index in 0..<size {
        if !simulated && start + index > 0 {
          @aio.sleep(interval)
        }
        let trace = @runner.acquire(plan, ep, timeout_ms=1000).0
        let raw = trace.to_json()
        bytes += json_bytes(raw).length()
        guard bytes < 16776000 else {
          raise UsageError("endurance segment exceeds 16 MiB")
        }
        traces.push(raw)
      }
      let encoded = json_bytes(
        Json::object(
          Map([
            ("start", Json(start)),
            ("previous", Json(previous)),
            ("traces", Json::array(traces)),
          ]),
        ),
      )
      @fs.remove((path + ".part")[:], allow_missing=true)
      write_file_atomically(path, encoded)
      encoded
    }
    let segment = job_fields(
      @json.parse(@utf8.decode(data[:])[:], reject_duplicate_keys=true),
      ["start", "previous", "traces"],
      "segment",
    )
    guard segment["start"] == Json(start) &&
      segment["previous"] == Json(previous) &&
      segment["traces"] is Array(items) &&
      items.length() == size else {
      raise UsageError("invalid segment chain")
    }
    for item in items {
      let result = plan.evaluate(@scpi.Trace::parse(item.stringify()[:]))
      match result.status() {
        1 => {
          blocked += 1
          streak = 0
        }
        2 => {
          failed += 1
          streak += 1
          if streak > longest {
            longest = streak
          }
        }
        _ => streak = 0
      }
      if result.status() != 1 && result.readings.get(0) is Some(reading) {
        if first is None {
          first = Some(reading.value)
        }
        last = Some(reading.value)
      }
      completed += 1
    }
    previous = sha256(data[:])
    stored += data.length().to_int64()
    if data.length() > peak {
      peak = data.length()
    }
  }
  let status = if blocked > 0 { 1 } else if failed > 0 { 2 } else { 0 }
  let drift = if first is Some(a) && last is Some(b) {
    Json(b - a)
  } else {
    Json::null()
  }
  let report = json_bytes(
    Json::object(
      Map([
        ("status", Json(status)),
        ("cycles", Json(completed)),
        ("virtual", Json(simulated)),
        (
          "scheduled_ms",
          Json((cycles.to_int64() * interval.to_int64()).to_double()),
        ),
        ("blocked", Json(blocked)),
        ("failed", Json(failed)),
        ("longest_failure", Json(longest)),
        ("first_reading_drift", drift),
        ("stored_bytes", Json(stored.to_double())),
        ("peak_segment_bytes", Json(peak)),
        ("last_sha256", Json(previous)),
      ]),
    ),
  )
  let summary = folder + "/summary.json"
  if verify || @fs.exists(summary[:]) {
    guard report == read_bytes(summary, 65536) else {
      raise UsageError("endurance summary mismatch")
    }
  } else {
    @fs.remove((summary + ".part")[:], allow_missing=true)
    write_file_atomically(summary, report)
  }
  line(@utf8.decode(report[:]))
  status
}
