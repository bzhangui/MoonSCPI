///|
pub struct Stability {
  role : String
  query : String
  lower : Double
  upper : Double
  spread : Double
  count : Int32
  interval_ms : Int32
  deadline_ms : Int32
}

///|
fn read_stability(
  item : Json?,
  roles : Array[BenchRole],
) -> Stability? raise ScpiError {
  guard item is Some(value) else { return None }
  let fields = object(value, "stability")
  known(
    fields,
    [
      "role", "query", "min", "max", "spread", "count", "interval_ms", "deadline_ms",
    ],
    "stability",
  )
  let role = required_text(fields, "role", "stability")
  let query = query_text(fields, "query", "stability")
  guard roles.iter().any(r => r.name == role) &&
    optional_bound(fields, "min", "stability") is Some(lower) &&
    optional_bound(fields, "max", "stability") is Some(upper) &&
    lower <= upper &&
    optional_bound(fields, "spread", "stability") is Some(spread) &&
    spread >= 0.0 &&
    optional_timeout(fields, "count", "stability", 128) is Some(count) &&
    count >= 2 &&
    optional_timeout(fields, "interval_ms", "stability", 60000)
    is Some(interval_ms) &&
    optional_timeout(fields, "deadline_ms", "stability", 3600000)
    is Some(deadline_ms) &&
    (count - 1) * interval_ms < deadline_ms else {
    raise PlanError(
      "invalid stability role, bounds, sample count or time budget",
    )
  }
  Some({ role, query, lower, upper, spread, count, interval_ms, deadline_ms, })
}

///|
pub fn Stability::decode(
  self : Stability,
  response : Response,
) -> Double raise ScpiError {
  guard response is Line(raw) else {
    raise MeasurementError("expected numeric settling probe")
  }
  finite(raw[:], self.query)
}

///|
pub fn Stability::ready(self : Stability, samples : Array[Double]) -> Bool {
  let start = samples.length() - self.count
  if start < 0 {
    return false
  }
  let mut low = self.upper
  let mut high = self.lower
  for index in start..<samples.length() {
    let value = samples[index]
    if !value.is_finite() || value < self.lower || value > self.upper {
      return false
    }
    if value < low {
      low = value
    }
    if value > high {
      high = value
    }
  }
  high - low <= self.spread
}

///|
pub struct AttemptQuality {
  recovered : Bool
  intermittent : Bool
  longest_failure : Int32
  transitions : Int32
}

///|
pub fn analyze_attempts(statuses : Array[Int32]) -> AttemptQuality {
  let mut previous = None
  let mut transitions = 0
  let mut streak = 0
  let mut longest_failure = 0
  for status in statuses {
    if status == 2 {
      streak += 1
      if streak > longest_failure {
        longest_failure = streak
      }
    } else {
      streak = 0
    }
    if status == 1 {
      continue
    }
    if previous is Some(old) && old != status {
      transitions += 1
    }
    previous = Some(status)
  }
  {
    recovered: statuses.get(0) == Some(2) && statuses.last() == Some(0),
    intermittent: transitions >= 2,
    longest_failure,
    transitions,
  }
}

///|
pub fn BenchReport::reading(
  self : BenchReport,
  role : String,
  step : String,
  unit : String,
) -> Double? {
  for pair in self.roles {
    if pair.0.role == role && pair.1.status() != 1 {
      let values = pair.1.readings.filter(r => r.step == step && r.unit == unit)
      if values.length() == 1 {
        return Some(values[0].value)
      }
    }
  }
  None
}

///|
/// Compare load voltages at matching input voltage with increasing current.
pub fn BenchReport::load_regulation(
  self : BenchReport,
  heavy : BenchReport,
) -> Double? {
  guard self.status != 1 &&
    heavy.status != 1 &&
    self.reading("supply", "voltage", "V") is Some(a) &&
    heavy.reading("supply", "voltage", "V") is Some(b) &&
    (a - b).abs() <= 0.001 &&
    self.reading("load", "current", "A") is Some(low) &&
    heavy.reading("load", "current", "A") is Some(high) &&
    low >= 0.0 &&
    high > low &&
    self.reading("load", "voltage", "V") is Some(light_v) &&
    heavy.reading("load", "voltage", "V") is Some(heavy_v) &&
    heavy_v > 0.0 else {
    return None
  }
  let percent = (light_v - heavy_v) / heavy_v * 100.0
  if percent.is_finite() {
    Some(percent)
  } else {
    None
  }
}

///|
pub fn BenchReport::efficiency(self : BenchReport) -> Double? {
  guard self.reading("supply", "voltage", "V") is Some(v) &&
    self.reading("supply", "current", "A") is Some(i) &&
    v > 0.0 &&
    i > 0.0 &&
    self.reading("load", "power", "W") is Some(power) &&
    power >= 0.0 else {
    return None
  }
  let result = power / (v * i) * 100.0
  if result.is_finite() {
    Some(result)
  } else {
    None
  }
}
