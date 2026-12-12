///|
priv struct CaptureProgress {
  mut context : String
  mut stage : String
  mut received : Int32
}

///|
priv suberror SessionDeadline

///|
async fn exchange(
  socket : @socket.Tcp,
  request : @scpi.Request,
  progress : CaptureProgress,
) -> (@scpi.Response, Bytes) {
  let decoder = @scpi.Decoder::new(request.mode)
  progress.stage = "write"
  socket.write(@utf8.encode((request.query + "\n")[:]))
  while true {
    progress.stage = "read"
    guard socket.read_some(max_len=4096) is Some(chunk) else { break }
    progress.received += chunk.length()
    progress.stage = "decode"
    if decoder.feed(chunk[:]) is Some(response) {
      return (response, decoder.wire())
    }
  }
  raise @scpi.FrameError(
    "connection closed after " +
    decoder.received().to_string() +
    " response bytes",
  )
}

///|
fn validate_endpoint(
  host : String,
  port : Int32,
  timeout_ms : Int32,
) -> Unit raise @scpi.ScpiError {
  guard @scpi.valid_endpoint(host, port) &&
    timeout_ms >= 1 &&
    timeout_ms <= 60000 else {
    raise @scpi.PlanError(
      "expected host, port 1..65535 and timeout 1..60000 ms",
    )
  }
}

///|
/// Read the identity of one explicitly configured instrument.
pub async fn identify(
  host : String,
  port~ : Int32,
  timeout_ms~ : Int32,
) -> String {
  validate_endpoint(host, port, timeout_ms)
  let socket = @aio.with_timeout(timeout_ms, () => {
    @socket.Tcp::connect_to_host(host[:], port~)
  })
  defer socket.close()
  let (response, _) = @aio.with_timeout(timeout_ms, () => {
    exchange(socket, { query: "*IDN?", mode: Text, }, {
      context: "query 1 *IDN?",
      stage: "write",
      received: 0,
    })
  })
  guard response is Line(identity) else {
    raise @scpi.MeasurementError("expected a text *IDN? response")
  }
  identity
}

///|
/// Record complete request/response pairs in order, retaining earlier pairs on failure.
/// Applies connection and query deadlines plus the plan's optional session deadline.
pub async fn capture(
  plan : @scpi.Plan,
  host : String,
  port~ : Int32 = 5025,
  timeout_ms~ : Int32 = 3000,
) -> @scpi.Trace {
  capture_checked(plan, host, _ => (), port~, timeout_ms~)
}

///|
/// Check the identity before issuing any measurement queries on this connection.
pub async fn capture_checked(
  plan : @scpi.Plan,
  host : String,
  validate_idn : (String) -> Unit raise @scpi.ScpiError,
  port~ : Int32,
  timeout_ms~ : Int32,
) -> @scpi.Trace {
  capture_on_socket(plan, host, validate_idn, port, timeout_ms, None, 0L).0
}

///|
async fn capture_on_socket(
  plan : @scpi.Plan,
  host : String,
  validate_idn : (String) -> Unit raise @scpi.ScpiError,
  port : Int32,
  timeout_ms : Int32,
  coordinate : BenchPreflight?,
  origin : Int64,
  validate_role~ : String = "",
) -> (@scpi.Trace, @scpi.CaptureWindow?) {
  let exchanges : Array[@scpi.Exchange] = []
  let mut arrived = false
  let mut started_ms = None
  let progress : CaptureProgress = {
    context: "connect",
    stage: "connect",
    received: 0,
  }
  let collect : async () -> Unit = () => {
    let socket = @aio.with_timeout(timeout_ms, () => {
      @socket.Tcp::connect_to_host(host[:], port~)
    })
    defer socket.close()
    let mut remaining = @scpi.MAX_CAPTURE_BYTES
    for index, entry in plan.scheduled_requests() {
      if index == plan.preflight_count() && coordinate is Some(preflight) {
        if preflight.stability is Some(rule) && rule.role == validate_role {
          progress.context = "settling " + rule.query
          @aio.with_timeout(rule.deadline_ms, () => {
            while !rule.ready(preflight.samples) {
              guard preflight.samples.length() < 1024 else {
                raise @scpi.MeasurementError("stability sample limit")
              }
              if !preflight.samples.is_empty() {
                @aio.sleep(rule.interval_ms)
              }
              progress.received = 0
              let (reading, _) = exchange(
                socket,
                { query: rule.query, mode: Text, },
                progress,
              )
              preflight.samples.push(rule.decode(reading))
            }
          })
        }
        arrived = true
        progress.context = "bench preflight"
        progress.stage = "barrier"
        progress.received = 0
        preflight.arrive(true)
        guard preflight.wait() else {
          raise @scpi.MeasurementError(
            "measurement skipped because another bench role failed preflight",
          )
        }
        started_ms = Some(@aio.now() - origin)
      }
      let (request, query_timeout) = entry
      progress.context = "query " +
        (index + 1).to_string() +
        " " +
        request.query
      progress.stage = "write"
      progress.received = 0
      let (response, bytes) = @aio.with_timeout(
        query_timeout.unwrap_or(timeout_ms),
        () => exchange(socket, request, progress),
      )
      remaining -= bytes.length()
      guard remaining >= 0 else {
        raise @scpi.FrameError("capture exceeds byte limit")
      }
      exchanges.push({ request, bytes, })
      progress.stage = "validate"
      if index == 0 {
        validate_idn(plan.verify_identification(response))
      } else if plan.configuration_at(index, response) is Some(observation) {
        observation.require_match()
      }
    }
  }
  let failure = try {
    validate_endpoint(host, port, timeout_ms)
    if plan.session_timeout_ms() is Some(ms) {
      @aio.with_timeout(ms, collect, error=SessionDeadline)
    } else {
      collect()
    }
    None
  } catch {
    error if @aio.is_being_cancelled() => raise error
    error => {
      let message = match error {
        SessionDeadline => "TimeoutError (session deadline)"
        @aio.TimeoutError =>
          "TimeoutError (" +
          (if progress.stage == "connect" {
            "connection deadline"
          } else {
            "query deadline"
          }) +
          ")"
        @scpi.PlanError(message)
        | @scpi.FrameError(message)
        | @scpi.TraceError(message)
        | @scpi.MeasurementError(message) => message
        error => error.to_string()
      }
      Some(
        progress.context +
        ": " +
        message +
        " [stage=" +
        progress.stage +
        ", received_bytes=" +
        progress.received.to_string() +
        "]",
      )
    }
  }
  let window : @scpi.CaptureWindow? = started_ms.map(started_ms => {
    started_ms,
    finished_ms: @aio.now() - origin,
  })
  if coordinate is Some(preflight) {
    if !arrived {
      preflight.arrive(false)
    } else if started_ms is None && failure is Some(_) {
      preflight.reject()
    }
  }
  ({ exchanges, failure, }, window)
}
