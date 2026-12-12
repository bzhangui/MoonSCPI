///|
/// Validated transport binding. Serial paths are restricted to instrument ports.
pub struct Endpoint {
  transport : String
  host : String
  port : Int32
  resource : String
  baud : Int32
  bits : Int32
  stops : Int32
  parity : Int32
  flow : Int32
  script : Trace?
  ending : String
}

///|
pub fn Endpoint::tcp(host : String, port : Int32) -> Endpoint {
  {
    transport: "tcp",
    script: None,
    host,
    port,
    resource: "",
    baud: 9600,
    bits: 8,
    stops: 1,
    parity: 0,
    flow: 0,
    ending: "\n",
  }
}

///|
fn digits(value : StringView) -> Bool {
  !value.is_empty() &&
  value.length() <= 6 &&
  (value.length() == 1 || !value.has_prefix("0")) &&
  value.iter().all(c => c >= '0' && c <= '9')
}

///|
fn serial_device(path : String) -> Bool {
  if path.has_prefix("pipe\\moonscpi-") {
    return digits(path[14:])
  }
  ["/dev/ttyUSB", "/dev/ttyACM", "/dev/ttyS", "/dev/pts/", "COM"]
  .iter()
  .any(prefix => path.has_prefix(prefix) && digits(path[prefix.length():]))
}

///|
fn visa_resource(resource : String) -> Bool {
  let parts = resource.split("::").to_array()
  guard parts.length() >= 3 &&
    parts.last() is Some("INSTR") &&
    resource.length() <= 200 &&
    parts
    .iter()
    .all(p => {
      !p.is_empty() &&
      p
      .iter()
      .all(c => {
        ascii_letter(c) || (c >= '0' && c <= '9') || c == '-' || c == '_'
      })
    }) else {
    return false
  }
  let bus = parts[0]
  if bus.has_prefix("USB") {
    return digits(bus[3:]) && (parts.length() == 5 || parts.length() == 6)
  }
  bus.has_prefix("GPIB") &&
  digits(bus[4:]) &&
  parts.length() == 3 &&
  digits(parts[1])
}

///|
pub fn Endpoint::parse(text : StringView) -> Endpoint raise ScpiError {
  let value = @json.parse(text, reject_duplicate_keys=true) catch {
    e => raise PlanError(e.to_string())
  }
  parse_endpoint(value)
}

///|
fn parse_endpoint(value : Json) -> Endpoint raise ScpiError {
  let fields = object(value, "endpoint")
  let transport = optional_text(fields, "transport", "endpoint", "tcp")
  if transport == "replay" || transport == "mock" {
    known(fields, ["transport", "trace"], "endpoint")
    guard fields.get("trace") is Some(raw) else {
      raise PlanError("missing trace")
    }
    let script = Trace::parse(raw.stringify()[:])
    guard script.failure is None && script.exchanges.length() > 0 else {
      raise PlanError("expected nonempty trace without failure")
    }
    return { ..Endpoint::tcp("offline", 1), transport, script: Some(script), }
  }
  let keys = ["transport", "terminator"]
  fn number(key : String, default_value : Int32) -> Int32 raise ScpiError {
    match fields.get(key) {
      None => default_value
      Some(Number(n, repr=_)) if n >= 1 &&
        n <= 1000000 &&
        n.to_int().to_double() == n => n.to_int()
      _ => raise PlanError("invalid endpoint " + key)
    }
  }
  let ending = match optional_text(fields, "terminator", "endpoint", "lf") {
    "lf" => "\n"
    "crlf" => "\r\n"
    "cr" => "\r"
    _ => raise PlanError("invalid endpoint terminator")
  }
  let (host, port) = if transport == "serial" {
    keys.push("device")
    let device = required_text(fields, "device", "endpoint")
    guard serial_device(device) else {
      raise PlanError("invalid serial device")
    }
    (device, 1)
  } else {
    guard ["tcp", "visa"].contains(transport) else {
      raise PlanError("unknown transport")
    }
    keys.push("host")
    keys.push("port")
    let host = required_text(fields, "host", "endpoint")
    let port = number("port", 0)
    guard valid_endpoint(host, port) else {
      raise PlanError("invalid endpoint host or port")
    }
    (host, port)
  }
  let resource = if transport == "visa" {
    keys.push("resource")
    let resource = required_text(fields, "resource", "endpoint")
    guard visa_resource(resource) && ending == "\n" else {
      raise PlanError("invalid VISA resource or framing")
    }
    resource
  } else {
    ""
  }
  if transport == "serial" {
    for key in ["baud_rate", "data_bits", "stop_bits", "parity", "flow"] {
      keys.push(key)
    }
  }
  known(fields, keys, "endpoint")
  let baud = number("baud_rate", 9600)
  let bits = number("data_bits", 8)
  let stops = number("stop_bits", 1)
  guard [1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200].contains(baud) &&
    (bits == 7 || bits == 8) &&
    stops <= 2 else {
    raise PlanError("invalid serial settings")
  }
  let parity = match optional_text(fields, "parity", "endpoint", "none") {
    "none" => 0
    "odd" => 1
    "even" => 2
    _ => raise PlanError("invalid parity")
  }
  let flow = match optional_text(fields, "flow", "endpoint", "none") {
    "none" => 0
    "software" => 1
    "hardware" => 2
    _ => raise PlanError("invalid flow")
  }
  {
    transport,
    host,
    port,
    script: None,
    resource,
    baud,
    bits,
    stops,
    parity,
    flow,
    ending,
  }
}

///|
pub fn Endpoint::key(self : Endpoint) -> String {
  if self.transport == "serial" {
    return "serial:" + self.host
  }
  let host = if self.host.to_lower() == "localhost" {
    "127.0.0.1"
  } else {
    self.host.to_lower()
  }
  host + "\n" + self.port.to_string() + self.resource
}

///|
pub fn Endpoint::simulated(self : Endpoint) -> Bool {
  self.host == "127.0.0.1" ||
  self.host == "::1" ||
  (
    self.transport == "serial" &&
    (
      self.host.has_prefix("/dev/pts/") ||
      self.host.has_prefix("pipe\\moonscpi-")
    )
  )
}

///|
pub fn Plan::retry_safe(self : Plan) -> Bool {
  self.expected_idn is Some(_) &&
  self
  .requests()
  .iter()
  .all(r => {
    [
      "*IDN?", "VOLT?", "CURR?", "FUNC?", "MEAS:VOLT?", "MEAS:CURR?", "MEAS:POW?",
      ":WAV:PRE?", ":WAV:DATA?", "MEAS:VOLT? (@1)", "MEAS:VOLT? (@2)", "MEAS:VOLT? (@3)",
      "MEAS:CURR? (@1)", "MEAS:CURR? (@2)", "MEAS:CURR? (@3)",
    ].contains(r.query)
  })
}

///|
pub fn Plan::check_endpoint(self : Plan, ep : Endpoint) -> Unit raise ScpiError {
  if ep.script is Some(trace) {
    self.verify_trace(trace)
    if ep.transport == "replay" {
      for entry in trace.exchanges {
        ignore(decode(entry.request.mode, entry.bytes[:]))
      }
    }
  }
}
