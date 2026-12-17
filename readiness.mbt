///|
/// A commissioning pass never runs a measurement step or settling poll.
pub fn Plan::readiness_queries(self : Plan) -> Array[String] raise ScpiError {
  guard self.expected_idn is Some(_) else {
    raise PlanError("readiness requires expected_idn")
  }
  let result = ["*IDN?"]
  for c in self.configuration_checks {
    let q = c.query.to_upper().trim_start(chars=":").to_owned()
    guard [
      "CONF?", "RANG?", "FUNC?", "OUTP?", "VOLT?", "CURR?", "WAV:FORM?", "WAV:SOUR?",
      "SENS:VOLT:DC:RANG?", "SENS:CURR:DC:RANG?", "SENS:FUNC?", "SAMP:COUN?", "TRIG:SOUR?",
    ].contains(q) else {
      raise PlanError("unsupported readiness query: " + c.query)
    }
    result.push(c.query)
  }
  result
}

///|
pub struct Readiness {
  identity : String?
  settings : Array[ConfigurationReading]
  failure : String?
}

///|
pub fn Readiness::to_json(self : Readiness) -> Json {
  Json::object(
    Map([
      ("identity", self.identity.map(s => Json(s)).unwrap_or(Json::null())),
      (
        "configuration",
        Json::array(self.settings.map(ConfigurationReading::to_json)),
      ),
      ("failure", self.failure.map(s => Json(s)).unwrap_or(Json::null())),
      ("ready", Json(self.failure is None)),
    ]),
  )
}

///|
/// Rebuild a readiness result from the exact ordered prefix of the plan.
pub fn Plan::readiness(self : Plan, trace : Trace) -> Readiness raise ScpiError {
  let queries = self.readiness_queries()
  guard trace.exchanges.length() <= queries.length() &&
    (trace.failure is Some(_) || trace.exchanges.length() == queries.length()) else {
    raise TraceError("incorrect readiness query count")
  }
  let mut identity = None
  let mut failure = None
  let settings = []
  for i, entry in trace.exchanges {
    guard failure is None &&
      entry.request.mode is Text &&
      entry.request.query == queries[i] else {
      raise TraceError("unexpected readiness exchange")
    }
    let response = decode(Text, entry.bytes[:])
    if i == 0 {
      if response is Line(raw) {
        identity = Some(raw.trim().to_owned())
      }
      ignore(self.verify_identification(response)) catch {
        e => failure = Some(e.message())
      }
    } else if self.configuration_at(i, response) is Some(reading) {
      settings.push(reading)
      failure = reading.failure
    }
  }
  {
    identity,
    settings,
    failure: if failure is Some(_) {
      failure
    } else {
      trace.failure
    },
  }
}

///|
pub fn Readiness::check_setting(
  self : Readiness,
  index : Int32,
  reading : ConfigurationReading,
) -> Unit raise ScpiError {
  guard self.failure is None &&
    self.settings.get(index) is Some(old) &&
    old.name == reading.name &&
    old.query == reading.query &&
    old.value == reading.value &&
    reading.failure is None else {
    raise MeasurementError("readiness drift: " + reading.name)
  }
}
