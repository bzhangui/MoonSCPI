///|
#derive(@debug.Debug)
pub(all) struct Limits {
  lower : Double?
  upper : Double?
}

///|
pub fn Limits::contains(self : Limits, n : Double) -> Bool {
  self.lower.map(bound => n >= bound).unwrap_or(true) &&
  self.upper.map(bound => n <= bound).unwrap_or(true)
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum Encoding {
  U8
  I8
  U16LE
  I16LE
  U16BE
  I16BE
}

///|
pub(all) enum Step {
  Scalar(
    name~ : String,
    query~ : String,
    samples~ : Int32,
    unit~ : String,
    limits~ : Limits,
  )
  Waveform(
    name~ : String,
    preamble~ : String,
    query~ : String,
    encoding~ : Encoding,
    terminator~ : Terminator,
    unit~ : String,
    limits~ : Limits,
  )
}

///|
priv struct PlannedStep {
  step : Step
  buffered : Bool
  timeout_ms : Int32?
}

///|
struct Plan {
  name : String
  expected_idn_prefix : String?
  expected_idn : String?
  profile : Profile?
  steps : Array[PlannedStep]
  configuration_checks : Array[ConfigurationCheck]
  session_timeout_ms : Int32?
}

///|
#derive(Eq, @debug.Debug)
pub(all) struct Request {
  query : String
  mode : Mode
}

///|
fn object(value : Json, path : String) -> Map[String, Json] raise ScpiError {
  guard value is Object(data) else {
    raise PlanError(path + " must be an object")
  }
  data
}

///|
fn known(
  fields : Map[String, Json],
  allowed : Array[String],
  path : String,
) -> Unit raise ScpiError {
  for key, _ in fields {
    guard allowed.contains(key) else {
      raise PlanError(path + " has unknown field " + key)
    }
  }
}

///|
fn required_text(
  fields : Map[String, Json],
  key : String,
  path : String,
) -> String raise ScpiError {
  guard fields.get(key) is Some(String(text)) &&
    !text.trim().is_empty() &&
    text.length() <= 240 &&
    !text.iter().any(ch => ch.to_int() < 32 || ch.to_int() == 127) else {
    raise PlanError(
      path +
      "." +
      key +
      " must be a non-empty single-line string of at most 240 characters",
    )
  }
  text
}

///|
fn optional_text(
  fields : Map[String, Json],
  key : String,
  path : String,
  fallback : String,
) -> String raise ScpiError {
  if fields.contains(key) {
    required_text(fields, key, path)
  } else {
    fallback
  }
}

///|
fn ascii_letter(char : Char) -> Bool {
  (char >= 'A' && char <= 'Z') || (char >= 'a' && char <= 'z')
}

///|
fn mnemonic(text : StringView) -> Bool {
  guard text.iter().next() is Some(first) && ascii_letter(first) else {
    return false
  }
  text
  .iter()
  .all(char => ascii_letter(char) || (char >= '0' && char <= '9') || char == '_')
}

///|
fn query_text(
  fields : Map[String, Json],
  key : String,
  path : String,
) -> String raise ScpiError {
  let query = required_text(fields, key, path)
  let error = PlanError(
    path + "." + key + " must be one argument-free SCPI query",
  )
  guard query.has_suffix("?") else { raise error }
  let header = query[:query.length() - 1]
  let valid = if header.has_prefix("*") {
    mnemonic(header[1:])
  } else {
    let hierarchy = if header.has_prefix(":") { header[1:] } else { header }
    hierarchy.split(":").all(mnemonic)
  }
  guard valid else { raise error }
  query
}

///|
// A nonzero decimal mantissa must not silently pass a zero limit.
fn rounded_to_zero(value : Double, text : StringView) -> Bool {
  if value != 0.0 {
    return false
  }
  for c in text {
    if c is ('e' | 'E') {
      break
    }
    if c >= '1' && c <= '9' {
      return true
    }
  }
  false
}

///|
fn optional_bound(
  fields : Map[String, Json],
  key : String,
  path : String,
) -> Double? raise ScpiError {
  match fields.get(key) {
    None => None
    Some(Number(value, repr~)) if !value.is_inf() &&
      !value.is_nan() &&
      !(repr is Some(raw) && rounded_to_zero(value, raw[:])) => Some(value)
    _ => raise PlanError(path + "." + key + " must be a finite number")
  }
}

///|
fn sample_count(value : Json, path : String) -> Int32 raise ScpiError {
  match value {
    Number(v, repr=_) if v >= 1.0 && v <= 100.0 && v.to_int().to_double() == v =>
      v.to_int()
    _ => raise PlanError(path + ".samples must be an integer from 1 to 100")
  }
}

///|
fn read_step(
  value : Json,
  path : String,
  profile : Profile?,
) -> PlannedStep raise ScpiError {
  let fields = object(value, path)
  let kind = required_text(fields, "kind", path)
  let name = required_text(fields, "name", path)
  let query = query_text(fields, "query", path)
  let unit = optional_text(fields, "unit", path, "")
  let lower = optional_bound(fields, "min", path)
  let upper = optional_bound(fields, "max", path)
  if lower is Some(low) && upper is Some(high) && low > high {
    raise PlanError(path + ".min exceeds .max")
  }
  let limits = { lower, upper, }
  let common = ["kind", "name", "query", "unit", "min", "max", "timeout_ms"]
  if profile is Some(_) &&
    kind != "scalar" &&
    !(profile is Some(Rigol) && kind == "waveform") &&
    !(profile is Some(Keithley) &&
    kind == "scalar-list" &&
    query.to_upper() == "FETC?") {
    raise PlanError(path + ": unsupported step for instrument profile")
  }
  let step = match kind {
    "scalar" | "scalar-list" => {
      common.push("samples")
      let (query, unit) = if profile is Some(instrument) {
        common.push("channel")
        let (wire_query, native_unit) = instrument.scalar_query(
          query,
          fields.get("channel"),
          path,
        )
        guard unit.is_empty() || unit == native_unit else {
          raise PlanError(
            path + ".unit must be " + native_unit + " for " + query,
          )
        }
        (wire_query, native_unit)
      } else {
        (query, unit)
      }
      known(fields, common, path)
      let samples = match fields.get("samples") {
        None if kind == "scalar" => 1
        None => raise PlanError(path + ".samples is required for scalar-list")
        Some(value) => sample_count(value, path)
      }
      Scalar(name~, query~, unit~, limits~, samples~)
    }
    "waveform" => {
      for field in ["preamble", "encoding", "terminator"] {
        common.push(field)
      }
      known(fields, common, path)
      let preamble = query_text(fields, "preamble", path)
      let encoding = match required_text(fields, "encoding", path) {
        "u8" => U8
        "i8" => I8
        "u16le" => U16LE
        "i16le" => I16LE
        "u16be" => U16BE
        "i16be" => I16BE
        _ =>
          raise PlanError(
            path + ".encoding must be u8, i8, u16le, i16le, u16be or i16be",
          )
      }
      let terminator = match optional_text(fields, "terminator", path, "lf") {
        "lf" => LF
        "crlf" => CRLF
        "none" => NoTerminator
        _ => raise PlanError(path + ".terminator must be lf, crlf or none")
      }
      if profile is Some(Rigol) &&
        !(preamble.to_upper() == ":WAV:PRE?" &&
        query.to_upper() == ":WAV:DATA?" &&
        encoding is U8 &&
        unit == "V") {
        raise PlanError("rigol-ds1000z needs :WAV:PRE?, :WAV:DATA?, u8 and V")
      }
      Waveform(name~, preamble~, query~, encoding~, terminator~, unit~, limits~)
    }
    _ => raise PlanError(path + ".kind must be scalar, scalar-list or waveform")
  }
  {
    step,
    buffered: kind == "scalar-list",
    timeout_ms: optional_timeout(fields, "timeout_ms", path, 60000),
  }
}

///|
/// Parse and validate the whole plan before attempting instrument I/O.
pub fn Plan::parse(text : StringView) -> Plan raise ScpiError {
  let root = @json.parse(
    text,
    reject_duplicate_keys=true,
    preserve_number_repr=true,
  ) catch {
    error => raise PlanError(error.to_string())
  }
  Plan::from_tree(root)
}

///|
fn Plan::from_tree(root : Json) -> Plan raise ScpiError {
  let fields = object(root, "plan")
  known(
    fields,
    [
      "name", "expected_idn_prefix", "expected_idn", "profile", "steps", "configuration_checks",
      "session_timeout_ms",
    ],
    "plan",
  )
  let name = required_text(fields, "name", "plan")
  let profile = profile_from_json(fields.get("profile"))
  let expected_idn_prefix = if fields.contains("expected_idn_prefix") {
    Some(required_text(fields, "expected_idn_prefix", "plan"))
  } else {
    None
  }
  let expected_idn = if fields.contains("expected_idn") {
    guard expected_idn_prefix is None else {
      raise PlanError(
        "plan.expected_idn and expected_idn_prefix are mutually exclusive",
      )
    }
    Some(required_text(fields, "expected_idn", "plan").trim().to_owned())
  } else {
    None
  }
  guard fields.get("steps") is Some(Array(items)) &&
    !items.is_empty() &&
    items.length() <= 64 else {
    raise PlanError("plan.steps must contain 1..64 steps")
  }
  let names : Map[String, Bool] = Map([])
  let steps = []
  for index, item in items {
    let step = read_step(item, "plan.steps[" + index.to_string() + "]", profile)
    let label = match step.step {
      Scalar(name~, ..) | Waveform(name~, ..) => name
    }
    guard !names.contains(label) else {
      raise PlanError("duplicate step name: " + label)
    }
    names[label] = true
    steps.push(step)
  }
  let configuration_checks = read_configuration(
    fields.get("configuration_checks"),
  )
  let session_timeout_ms = optional_timeout(
    fields, "session_timeout_ms", "plan", 3600000,
  )
  let plan = {
    name,
    expected_idn_prefix,
    expected_idn,
    profile,
    steps,
    configuration_checks,
    session_timeout_ms,
  }
  let requests = plan.requests()
  guard requests.length() <= 256 else {
    raise PlanError("plan exceeds 256 queries")
  }
  for check in configuration_checks {
    let query = check.query.to_upper().trim_start(chars=":")
    guard query != "*IDN?" &&
      !requests[1 + configuration_checks.length():]
      .iter()
      .any(request => request.query.to_upper().trim_start(chars=":") == query) else {
      raise PlanError(
        "configuration " + check.name + " must use a separate readback query",
      )
    }
  }
  plan
}

///|
/// The request and optional query deadline in send order, including configuration.
pub fn Plan::scheduled_requests(self : Plan) -> Array[(Request, Int32?)] {
  let result = [({ query: "*IDN?", mode: Text, }, None)]
  for check in self.configuration_checks {
    result.push(({ query: check.query, mode: Text, }, check.timeout_ms))
  }
  for item in self.steps {
    let timeout = item.timeout_ms
    match item.step {
      Scalar(query~, ..) if item.buffered =>
        result.push(({ query, mode: Text, }, timeout))
      Scalar(query~, samples~, ..) =>
        for _ in 0..<samples {
          result.push(({ query, mode: Text, }, timeout))
        }
      Waveform(preamble~, query~, terminator~, ..) => {
        result.push(({ query: preamble, mode: Text, }, timeout))
        result.push(({ query, mode: Block(terminator), }, timeout))
      }
    }
  }
  result
}

///|
pub fn Plan::requests(self : Plan) -> Array[Request] {
  self.scheduled_requests().map(entry => entry.0)
}

///|
/// Queries that must succeed before measurement queries can be sent.
pub fn Plan::preflight_count(self : Plan) -> Int32 {
  1 + self.configuration_checks.length()
}

///|
pub fn Plan::session_timeout_ms(self : Plan) -> Int32? {
  self.session_timeout_ms
}

///|
/// Describe the actual wire requests without connecting to an instrument.
pub fn Plan::describe_requests(self : Plan) -> Json {
  let requests = self
    .scheduled_requests()
    .mapi((index, entry) => {
      let (request, timeout) = entry
      let fields = Map([
        ("query_number", Json(index + 1)),
        ("query", Json(request.query)),
        ("mode", Json(request.mode.name())),
      ])
      if timeout is Some(value) {
        fields["timeout_ms"] = Json(value)
      }
      Json::object(fields)
    })
  let profile = match self.profile {
    Some(Keithley) => Json("keithley-2000")
    Some(Load8600) => Json("bk-8600")
    Some(Rigol) => Json("rigol-ds1000z")
    Some(Descriptor(value, _, _, _)) => value
    Some(KeysightE36300) => Json("keysight-e36300")
    None => Json::null()
  }
  let fields = Map([
    ("format", Json("moonscpi-plan-requests-v1")),
    ("plan", Json(self.name)),
    ("profile", profile),
    (
      "expected_idn",
      self.expected_idn.map(value => Json(value)).unwrap_or(Json::null()),
    ),
    (
      "expected_idn_prefix",
      self.expected_idn_prefix.map(value => Json(value)).unwrap_or(Json::null()),
    ),
    ("requests", Json::array(requests)),
  ])
  if !self.configuration_checks.is_empty() {
    fields["configuration_checks"] = Json::array(
      self.configuration_checks.map(ConfigurationCheck::describe),
    )
  }
  if self.session_timeout_ms is Some(value) {
    fields["session_timeout_ms"] = Json(value)
  }
  Json::object(fields)
}

///|
pub fn Plan::verify_identification(
  self : Plan,
  response : Response,
) -> String raise ScpiError {
  guard response is Line(raw) && !raw.trim().is_empty() else {
    raise MeasurementError("*IDN? must return non-empty text")
  }
  let identity = raw.trim().to_owned()
  if self.profile is Some(instrument) {
    instrument.verify_identity(identity)
  }
  if self.expected_idn_prefix is Some(prefix) && !identity.has_prefix(prefix) {
    raise MeasurementError(
      "instrument identification does not match plan prefix " + prefix,
    )
  }
  if self.expected_idn is Some(expected) && identity != expected {
    raise MeasurementError(
      "instrument identification does not match exact plan identity " + expected,
    )
  }
  identity
}
