///|
priv enum ConfigurationRule {
  ExactText(String)
  NumericRange(Limits)
}

///|
priv struct ConfigurationCheck {
  name : String
  query : String
  rule : ConfigurationRule
  timeout_ms : Int32?
}

///|
pub struct ConfigurationReading {
  name : String
  query : String
  value : Json
  failure : String?
}

///|
fn optional_timeout(
  fields : Map[String, Json],
  key : String,
  path : String,
  maximum : Int32,
) -> Int32? raise ScpiError {
  match fields.get(key) {
    None => None
    Some(Number(value, repr=_)) if value >= 1.0 &&
      value <= maximum.to_double() &&
      value == value.to_int().to_double() => Some(value.to_int())
    _ =>
      raise PlanError(
        path +
        "." +
        key +
        " must be an integer from 1 to " +
        maximum.to_string(),
      )
  }
}

///|
fn read_configuration(
  value : Json?,
) -> Array[ConfigurationCheck] raise ScpiError {
  guard value is Some(value) else { return [] }
  guard value is Array(items) && items.length() <= 16 else {
    raise PlanError("plan.configuration_checks must contain at most 16 checks")
  }
  let checks : Array[ConfigurationCheck] = []
  for index, item in items {
    let path = "plan.configuration_checks[" + index.to_string() + "]"
    let fields = object(item, path)
    known(fields, ["name", "query", "equals", "min", "max", "timeout_ms"], path)
    let name = required_text(fields, "name", path)
    let query = query_text(fields, "query", path)
    guard !checks.iter().any(check => check.name == name) else {
      raise PlanError(path + ": duplicate configuration name " + name)
    }
    let lower = optional_bound(fields, "min", path)
    let upper = optional_bound(fields, "max", path)
    let rule = match (fields.contains("equals"), lower, upper) {
      (true, None, None) =>
        ExactText(required_text(fields, "equals", path).trim().to_owned())
      (false, Some(low), Some(high)) if low <= high =>
        NumericRange({ lower, upper, })
      _ =>
        raise PlanError(
          path + " requires equals text or an ordered min/max range",
        )
    }
    checks.push({
      name,
      query,
      rule,
      timeout_ms: optional_timeout(fields, "timeout_ms", path, 60000),
    })
  }
  checks
}

///|
fn ConfigurationCheck::describe(self : ConfigurationCheck) -> Json {
  let fields = Map([("name", Json(self.name)), ("query", Json(self.query))])
  match self.rule {
    ExactText(value) => fields["equals"] = Json(value)
    NumericRange(limits) => {
      fields["min"] = Json(limits.lower.unwrap())
      fields["max"] = Json(limits.upper.unwrap())
    }
  }
  Json::object(fields)
}

///|
fn ConfigurationCheck::observe(
  self : ConfigurationCheck,
  response : Response,
) -> ConfigurationReading {
  let context = "configuration " + self.name
  let (value, accepted) = try {
    guard response is Line(raw) && !raw.trim().is_empty() else {
      raise MeasurementError(context + ": expected non-empty text")
    }
    match self.rule {
      ExactText(expected) => {
        let value = raw.trim().to_owned()
        (Json(value), value == expected)
      }
      NumericRange(limits) => {
        let value = finite(raw[:], context)
        (Json(value), limits.contains(value))
      }
    }
  } catch {
    error =>
      return {
        name: self.name,
        query: self.query,
        value: Json::null(),
        failure: Some(error.message()),
      }
  }
  let failure = if accepted {
    None
  } else {
    Some(context + ": value " + value.stringify() + " does not match plan")
  }
  { name: self.name, query: self.query, value, failure, }
}

///|
pub fn ConfigurationReading::require_match(
  self : ConfigurationReading,
) -> Unit raise ScpiError {
  if self.failure is Some(message) {
    raise MeasurementError(message)
  }
}

///|
fn ConfigurationReading::to_json(self : ConfigurationReading) -> Json {
  Json::object(
    Map([
      ("name", Json(self.name)),
      ("query", Json(self.query)),
      ("value", self.value),
      ("passed", Json(self.failure is None)),
      (
        "failure",
        self.failure.map(value => Json(value)).unwrap_or(Json::null()),
      ),
    ]),
  )
}

///|
/// Inspect a configuration response at its zero-based position in the wire schedule.
pub fn Plan::configuration_at(
  self : Plan,
  index : Int32,
  response : Response,
) -> ConfigurationReading? {
  guard index > 0 && self.configuration_checks.get(index - 1) is Some(check) else {
    return None
  }
  Some(check.observe(response))
}

///|
pub fn Report::configuration_json(self : Report) -> Json? {
  if self.configuration_count == 0 {
    None
  } else {
    Some(Json::array(self.configuration.map(ConfigurationReading::to_json)))
  }
}

///|
/// Compare valid readback values by name and query. Incomplete transport evidence
/// is handled by the caller as a measurement error.
pub fn Report::configuration_issue(
  self : Report,
  candidate : Report,
) -> (String, Array[String])? {
  let failed = []
  for readings in [self.configuration, candidate.configuration] {
    for row in readings {
      if row.failure is Some(_) && !failed.contains(row.name) {
        failed.push(row.name)
      }
    }
  }
  if !failed.is_empty() {
    return Some(("configuration_mismatch", failed))
  }
  guard self.configuration.length() == self.configuration_count &&
    candidate.configuration.length() == candidate.configuration_count else {
    return None
  }
  let next = Map::from_array(
    candidate.configuration.map(row => (row.name, row)),
  )
  let changed = []
  for row in self.configuration {
    match next.get(row.name) {
      Some(after) if row.query == after.query && row.value == after.value => ()
      _ => changed.push(row.name)
    }
    next.remove(row.name)
  }
  for name, _ in next {
    changed.push(name)
  }
  if changed.is_empty() {
    None
  } else {
    Some(("configuration_changed", changed))
  }
}
