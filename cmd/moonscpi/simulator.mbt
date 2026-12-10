///|
enum SimInstrument {
  SimPower
  SimPowerPro
  SimDmm
  SimScope
}

///|
enum SimFault {
  SimNormal
  SimIdentityMismatch
  SimTimeout
  SimTruncated
}

///|
struct Simulator {
  profile : SimInstrument
  port : Int32
  sessions : Int32
  fault : SimFault
  drift : Double
}

///|
fn parse_simulator(source : String) -> Simulator raise {
  let data = @json.parse(source[:], reject_duplicate_keys=true)
  let fields = job_fields(
    data,
    ["format", "profile", "port", "sessions", "fault", "drift"],
    "simulator",
  )
  guard fields["format"] is String("moonscpi-simulator-v1") &&
    fields["port"] is Number(port, repr=_) &&
    port >= 0.0 &&
    port <= 65535.0 &&
    port == port.to_int().to_double() &&
    fields["sessions"] is Number(sessions, repr=_) &&
    sessions >= 1.0 &&
    sessions <= 256.0 &&
    sessions == sessions.to_int().to_double() &&
    fields["drift"] is Number(drift, repr=_) &&
    drift.abs() <= 1000.0 else {
    raise UsageError("invalid simulator format, port, session count or drift")
  }
  let profile = match fields["profile"] {
    String("power") => SimPower
    String("power-pro") => SimPowerPro
    String("dmm") => SimDmm
    String("scope") => SimScope
    _ =>
      raise UsageError(
        "simulator profile must be power, power-pro, dmm or scope",
      )
  }
  let fault = match fields["fault"] {
    String("none") => SimNormal
    String("identity") => SimIdentityMismatch
    String("timeout") => SimTimeout
    String("truncated") => SimTruncated
    _ =>
      raise UsageError(
        "simulator fault must be none, identity, timeout or truncated",
      )
  }
  { profile, port: port.to_int(), sessions: sessions.to_int(), fault, drift, }
}

///|
fn Simulator::identity(self : Simulator) -> Bytes {
  if self.fault is SimIdentityMismatch {
    return b"MoonSCPI,SimOther,DEMO,9.0\n"
  }
  match self.profile {
    SimPower => b"MoonSCPI,SimPSU,DEMO,1.0\n"
    SimPowerPro => b"MoonSCPI,SimPSU-Pro,DEMO,2.0\n"
    SimDmm => b"MoonSCPI,SimDMM,DEMO,1.0\n"
    SimScope => b"MoonSCPI,SimScope,DEMO,1.0\n"
  }
}

///|
fn Simulator::measurement(
  self : Simulator,
  query : String,
  sample : Int32,
) -> Bytes raise UsageError {
  let text = match (self.profile, query) {
    (SimPower | SimPowerPro, "MEAS:VOLT?") => (4.98 + self.drift).to_string()
    (SimPower | SimPowerPro, "MEAS:CURR?") => "0.25"
    (SimDmm, "READ?") =>
      ([5.001, 4.999, 5.0][sample % 3] + self.drift).to_string()
    (SimDmm, "FETC?" | "FETCH?") =>
      [5.001, 4.999, 5.0]
      .map(value => (value + self.drift).to_string())
      .join(",")
    (SimScope, "WAV:PRE?") =>
      "0,0,5,1,0.001,-0.001,1,0.02," + (-0.25 + self.drift).to_string() + ",100"
    (SimScope, "WAV:DATA?") => return b"#15\x64\x7d\x9b\x5a\x69\n"
    _ => raise UsageError("simulator does not recognize query: " + query)
  }
  @utf8.encode((text + "\n")[:])
}

///|
async fn read_sim_query(stream : @socket.Tcp) -> String? {
  let bytes = @buffer.Buffer()
  for _ in 0..<256 {
    match stream.read_some(max_len=1) {
      None if bytes.length() == 0 => return None
      None => raise UsageError("truncated simulator query")
      Some(next) if next[0] == b'\n' =>
        return Some(
          @utf8.decode(bytes.to_bytes()[:]).trim().to_owned().to_upper(),
        )
      Some(next) => bytes.write_bytesview(next[:])
    }
  }
  raise UsageError("simulator query exceeds 255 bytes")
}

///|
async fn Simulator::serve(self : Simulator, stream : @socket.Tcp) -> Unit {
  let mut sample = 0
  while @aio.with_timeout(65000, () => read_sim_query(stream)) is Some(raw) {
    let query = if raw.has_prefix(":") { raw[1:].to_owned() } else { raw }
    if query == "*IDN?" {
      stream.write(self.identity())
      continue
    }
    let reply = self.measurement(query, sample)
    sample += 1
    if self.fault is SimTimeout {
      ignore(@aio.with_timeout(65000, () => stream.read_some(max_len=1))) catch {
        error if @aio.is_being_cancelled() => raise error
        _ => ()
      }
      return
    }
    if self.fault is SimTruncated &&
      (!(self.profile is SimScope) || query == "WAV:DATA?") {
      let length = if self.profile is SimScope { 5 } else { reply.length() - 1 }
      stream.write(reply[:length].to_owned())
      return
    }
    stream.write(reply)
  }
}

///|
async fn simulate_instrument(path : String) -> Int32 {
  let simulation = parse_simulator(read_text(path, 16384))
  let host = "127.0.0.1"
  let address = @socket.Addr::parse(
    (host + ":" + simulation.port.to_string())[:],
  )
  let server = @socket.TcpServer(address)
  defer server.close()
  line(
    Json::object(
      Map([
        ("format", Json("moonscpi-simulator-ready-v1")),
        ("host", Json(host)),
        ("port", Json(server.addr.port())),
        ("sessions", Json(simulation.sessions)),
      ]),
    ).stringify(),
  )
  for _ in 0..<simulation.sessions {
    let (stream, _) = server.accept()
    defer stream.close()
    simulation.serve(stream)
  }
  0
}
