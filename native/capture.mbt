///|
async fn exchange(
  socket : @socket.Tcp,
  request : @scpi.Request,
) -> (@scpi.Response, Bytes) {
  let decoder = @scpi.Decoder::new(request.mode)
  socket.write(@utf8.encode((request.query + "\n")[:]))
  while socket.read_some(max_len=4096) is Some(chunk) {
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
    exchange(socket, { query: "*IDN?", mode: Text, })
  })
  guard response is Line(identity) else {
    raise @scpi.MeasurementError("expected a text *IDN? response")
  }
  identity
}

///|
/// Record complete request/response pairs in order, retaining earlier pairs on failure.
/// Applies a separate deadline to the connection and to each query.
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
  let exchanges : Array[@scpi.Exchange] = []
  let mut context = "connect"
  let failure = try {
    validate_endpoint(host, port, timeout_ms)
    let socket = @aio.with_timeout(timeout_ms, () => {
      @socket.Tcp::connect_to_host(host[:], port~)
    })
    defer socket.close()
    let mut remaining = @scpi.MAX_CAPTURE_BYTES
    for index, request in plan.requests() {
      context = "query " + (index + 1).to_string() + " " + request.query
      let (response, bytes) = @aio.with_timeout(timeout_ms, () => {
        exchange(socket, request)
      })
      remaining -= bytes.length()
      guard remaining >= 0 else {
        raise @scpi.FrameError("capture exceeds byte limit")
      }
      exchanges.push({ request, bytes, })
      if index == 0 {
        validate_idn(plan.verify_identification(response))
      }
    }
    None
  } catch {
    error if @aio.is_being_cancelled() => raise error
    @scpi.PlanError(message)
    | @scpi.FrameError(message)
    | @scpi.TraceError(message)
    | @scpi.MeasurementError(message) => Some(context + ": " + message)
    error => Some(context + ": " + error.to_string())
  }
  { exchanges, failure, }
}
