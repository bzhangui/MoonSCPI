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
/// Record complete request/response pairs in order, retaining earlier pairs on failure.
/// Applies a separate deadline to the connection and to each query.
pub async fn capture(
  plan : @scpi.Plan,
  host : String,
  port~ : Int32 = 5025,
  timeout_ms~ : Int32 = 3000,
) -> @scpi.Trace {
  let exchanges : Array[@scpi.Exchange] = []
  let mut context = "connect"
  let failure = try {
    guard !host.is_empty() &&
      host.length() <= 253 &&
      host.iter().all(char => char.to_int() > 32 && char.to_int() != 127) &&
      port >= 1 &&
      port <= 65535 &&
      timeout_ms >= 1 &&
      timeout_ms <= 60000 else {
      raise @scpi.PlanError(
        "expected host, port 1..65535 and timeout 1..60000 ms",
      )
    }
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
        ignore(plan.verify_identification(response))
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
