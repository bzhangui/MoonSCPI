///|
struct Tolerances {
  by_unit : Map[String, Double]
}

///|
pub fn Tolerances::exact() -> Tolerances {
  { by_unit: Map([]), }
}

///|
/// Read absolute tolerance by unit. Omitted units compare exactly.
pub fn Tolerances::parse(text : StringView) -> Tolerances raise ScpiError {
  let value = @json.parse(
    text,
    reject_duplicate_keys=true,
    preserve_number_repr=true,
  ) catch {
    error => raise PlanError(error.to_string())
  }
  let fields = object(value, "tolerances")
  guard fields.length() <= 64 else {
    raise PlanError("tolerances must have at most 64 units")
  }
  let by_unit = Map([])
  for unit, entry in fields {
    guard unit.length() <= 240 &&
      unit.iter().all(char => char.to_int() >= 32 && char.to_int() != 127) &&
      entry is Number(tolerance, repr~) &&
      !(repr is Some(raw) && rounded_to_zero(tolerance, raw[:])) &&
      tolerance >= 0.0 &&
      !tolerance.is_inf() else {
      raise PlanError(
        "each tolerance must be a finite nonnegative number by unit",
      )
    }
    by_unit[unit] = tolerance
  }
  { by_unit, }
}

///|
pub struct ReadingsDiff {
  mut stable : Int32
  mut within_tolerance : Int32
  mut beyond_tolerance : Int32
  mut verdict_changes : Int32
  mut incomparable : Int32
  priv details : Array[Json]
}

///|
pub fn ReadingsDiff::to_json(self : ReadingsDiff) -> Json {
  Json::object(
    Map([
      ("stable", Json(self.stable)),
      ("within_tolerance", Json(self.within_tolerance)),
      ("beyond_tolerance", Json(self.beyond_tolerance)),
      ("verdict_changes", Json(self.verdict_changes)),
      ("incomparable", Json(self.incomparable)),
      ("details", Json::array(self.details)),
    ]),
  )
}

///|
fn reading_value(reading : Reading) -> Json {
  Json::object(
    Map([
      ("unit", Json(reading.unit)),
      ("value", Json(reading.value)),
      ("seconds", reading.seconds.map(n => Json(n)).unwrap_or(Json::null())),
      ("passed", Json(reading.passed)),
    ]),
  )
}

///|
fn ReadingsDiff::skip(
  self : ReadingsDiff,
  step : String,
  index : Int32,
  before : Reading?,
  after : Reading?,
  reason : String,
) -> Unit {
  self.incomparable += 1
  self.details.push(
    Json::object(
      Map([
        ("step", Json(step)),
        ("index", Json(index)),
        ("baseline", before.map(reading_value).unwrap_or(Json::null())),
        ("current", after.map(reading_value).unwrap_or(Json::null())),
        ("reason", Json(reason)),
      ]),
    ),
  )
}

///|
// Align the shortest round-trip decimal representations only at the
// floating-point boundary. No fixed epsilon is added to an instrument limit.
fn decimal_parts(value : Double) -> (@bigint.BigInt, Int32) {
  let mut n = @bigint.BigInt::from_int(0)
  let ten = @bigint.BigInt::from_int(10)
  let mut scale = 0
  let mut fraction = false
  let mut exponent = false
  let mut sign = 1
  let mut power = 0
  for c in value.abs().to_string() {
    match c {
      '.' => fraction = true
      'e' | 'E' => exponent = true
      '+' => ()
      '-' => sign = -1
      _ if exponent => power = power * 10 + (c.to_int() - 48)
      _ => {
        n = n * ten + @bigint.BigInt::from_int(c.to_int() - 48)
        if fraction {
          scale += 1
        }
      }
    }
  }
  (if value < 0.0 { -n } else { n }, sign * power - scale)
}

///|
fn outside_tolerance(
  a : Double,
  b : Double,
  distance : Double,
  limit : Double,
) -> Bool {
  if limit == 0.0 || distance == 0.0 {
    return distance > limit
  }
  // The fast path excludes values too far apart for representation error.
  let magnitude = a.abs().max(b.abs()).max(limit)
  if (distance - limit).abs() > magnitude * 1.0e-15 {
    return distance > limit
  }
  let (x, ex) = decimal_parts(a)
  let (y, ey) = decimal_parts(b)
  let (t, et) = decimal_parts(limit)
  let common = ex.min(ey).min(et)
  let ten = @bigint.BigInt::from_int(10)
  fn align(n : @bigint.BigInt, e : Int32) -> @bigint.BigInt {
    if e == common {
      n
    } else {
      n * ten.pow(@bigint.BigInt::from_int(e - common))
    }
  }
  (align(x, ex) - align(y, ey)).abs() > align(t, et)
}

///|
fn ReadingsDiff::compare_pair(
  self : ReadingsDiff,
  before : Reading,
  after : Reading,
  tolerance : Double,
  command_difference : String?,
) -> Unit {
  let delta = after.value - before.value
  let reason = if before.unit != after.unit {
    Some("unit_changed")
  } else if command_difference is Some(_) {
    command_difference
  } else if before.seconds != after.seconds {
    Some("time_changed")
  } else if delta.is_inf() || delta.is_nan() {
    Some("non_finite_delta")
  } else {
    None
  }
  if reason is Some(message) {
    self.skip(before.step, before.index, Some(before), Some(after), message)
    return
  }
  let verdict_changed = before.passed != after.passed
  let exceeds = outside_tolerance(
    before.value,
    after.value,
    delta.abs(),
    tolerance,
  )
  if verdict_changed {
    self.verdict_changes += 1
  }
  if exceeds {
    self.beyond_tolerance += 1
  } else if delta != 0.0 {
    self.within_tolerance += 1
  } else if !verdict_changed {
    self.stable += 1
    return
  }
  self.details.push(
    Json::object(
      Map([
        ("step", Json(before.step)),
        ("index", Json(before.index)),
        ("baseline", reading_value(before)),
        ("current", reading_value(after)),
        ("delta", Json(delta)),
        ("tolerance", Json(tolerance)),
        ("exceeds_tolerance", Json(exceeds)),
        ("verdict_changed", Json(verdict_changed)),
      ]),
    ),
  )
}

///|
#derive(Eq)
priv enum Acquisition {
  Repeated
  Buffered(Int32)
  Wave(Encoding, Bool)
}

///|
fn Plan::step_queries(
  self : Plan,
) -> Map[String, (String, String?, Acquisition)] {
  let commands = Map([])
  for item in self.steps {
    match item.step {
      Scalar(name~, query~, samples~, ..) if item.buffered =>
        commands[name] = (query, None, Buffered(samples))
      Scalar(name~, query~, ..) => commands[name] = (query, None, Repeated)
      Waveform(name~, query~, preamble~, encoding~, ..) =>
        commands[name] = (
          query,
          Some(preamble),
          Wave(encoding, self.profile is Some(Rigol)),
        )
    }
  }
  commands
}

///|
fn command_difference(
  before : (String, String?, Acquisition)?,
  after : (String, String?, Acquisition)?,
) -> String? {
  if before == after {
    None
  } else if before is Some((query, preamble, _)) &&
    after is Some((next_query, next_preamble, _)) &&
    query == next_query &&
    preamble == next_preamble {
    Some("acquisition_changed")
  } else {
    Some("query_changed")
  }
}

///|
/// Match by step and sample index. Compare numeric values only for the same query,
/// unit and sample time. Each view must come from evaluation of its matching plan.
pub fn Plan::compare_readings(
  self : Plan,
  candidate : Plan,
  baseline : ArrayView[Reading],
  current : ArrayView[Reading],
  tolerances : Tolerances,
) -> ReadingsDiff {
  let changes = {
    stable: 0,
    within_tolerance: 0,
    beyond_tolerance: 0,
    verdict_changes: 0,
    incomparable: 0,
    details: [],
  }
  let baseline_queries = self.step_queries()
  let current_queries = candidate.step_queries()
  let remaining = Map([])
  for row in current {
    remaining[(row.step, row.index)] = row
  }
  for row in baseline {
    let key = (row.step, row.index)
    if remaining.get(key) is Some(after) {
      remaining.remove(key)
      changes.compare_pair(
        row,
        after,
        tolerances.by_unit.get(row.unit).unwrap_or(0.0),
        command_difference(
          baseline_queries.get(row.step),
          current_queries.get(row.step),
        ),
      )
    } else {
      changes.skip(row.step, row.index, Some(row), None, "missing_current")
    }
  }
  for row in current {
    if remaining.contains((row.step, row.index)) {
      changes.skip(row.step, row.index, None, Some(row), "missing_baseline")
    }
  }
  changes
}
