///|
pub const MAX_REPORT_POINTS = 200000

///|
pub(all) struct Reading {
  step : String
  index : Int32
  seconds : Double?
  value : Double
  unit : String
  passed : Bool
}

///|
pub struct Report {
  plan : String
  identity : String?
  readings : Array[Sample]
  failure : String?
  priv configuration : Array[ConfigurationReading]
  priv configuration_count : Int32
  priv spans : Map[String, Millivolts]
}

///|
pub fn Report::status(self : Report) -> Int32 {
  if self.failure is Some(_) {
    1
  } else if self.readings.iter().all(reading => reading.passed) {
    0
  } else {
    2
  }
}

///|
fn finite(text : StringView, context : String) -> Double raise ScpiError {
  let text = text.trim()
  guard !text.is_empty() &&
    text.length() <= 128 &&
    text
    .iter()
    .all(char => {
      (char >= '0' && char <= '9') || char is ('+' | '-' | '.' | 'e' | 'E')
    }) else {
    raise MeasurementError(context + ": invalid numeric response")
  }
  let number = @string.parse_double(text) catch {
    _ => raise MeasurementError(context + ": invalid numeric response")
  }
  guard !number.is_nan() && !number.is_inf() else {
    raise MeasurementError(context + ": response is not finite")
  }
  guard !rounded_to_zero(number, text) else {
    raise MeasurementError(context + ": numeric response underflow")
  }
  number
}

///|
fn scalar_from(record : Exchange, context : String) -> Double raise ScpiError {
  guard decode(record.request.mode, record.bytes[:]) is Line(text) else {
    raise MeasurementError(context + ": expected text")
  }
  finite(text[:], context)
}

///|
fn scalar_list_from(
  record : Exchange,
  name : String,
  samples : Int32,
) -> Array[Double] raise ScpiError {
  guard decode(record.request.mode, record.bytes[:]) is Line(text) else {
    raise MeasurementError(name + ": expected text")
  }
  let values = Array(capacity=samples)
  let wrong_count = MeasurementError(
    name + ": expected exactly " + samples.to_string() + " numeric readings",
  )
  for item in text.split(",") {
    guard values.length() < samples else { raise wrong_count }
    let context = name + " sample " + (values.length() + 1).to_string()
    values.push(finite(item, context))
  }
  guard values.length() == samples else { raise wrong_count }
  values
}

///|
// Compare affine waveforms in the same decimal representation as tolerances.
// Align the gain, offset and limits once per waveform, never per sample.
priv struct WaveScale {
  gain : @bigint.BigInt
  offset : @bigint.BigInt
  exponent : Int32
  lower : @bigint.BigInt?
  upper : @bigint.BigInt?
}

///|
fn WaveScale::new(
  dy : Double,
  oy : Double,
  ry : Double,
  rigol : Bool,
  limits : Limits,
) -> WaveScale {
  let (gain, eg) = decimal_parts(dy)
  let (origin, eo) = decimal_parts(oy)
  let (reference, er) = decimal_parts(ry)
  let lower = limits.lower.map(decimal_parts)
  let upper = limits.upper.map(decimal_parts)
  // Standard: raw * dy - ry * dy + oy. Rigol: raw * dy - ry * dy - oy * dy.
  let (bias, eb) = if rigol { (-origin * gain, eo + eg) } else { (origin, eo) }
  let mut common = eg.min(er + eg).min(eb)
  if lower is Some((_, e)) {
    common = common.min(e)
  }
  if upper is Some((_, e)) {
    common = common.min(e)
  }
  {
    gain: decimal_align(gain, eg, common),
    offset: decimal_align(bias, eb, common) -
    decimal_align(reference * gain, er + eg, common),
    exponent: common,
    lower: lower.map(x => decimal_align(x.0, x.1, common)),
    upper: upper.map(x => decimal_align(x.0, x.1, common)),
  }
}

///|
fn WaveScale::resolve(
  self : WaveScale,
  raw : Int32,
  limits : Limits,
) -> (Double, Bool) raise ScpiError {
  let exact = self.gain * @bigint.BigInt::from_int(raw) + self.offset
  let passed = self.lower.map(n => exact >= n).unwrap_or(true) &&
    self.upper.map(n => exact <= n).unwrap_or(true)
  if self.lower is Some(n) && exact == n {
    return (limits.lower.unwrap(), passed)
  }
  if self.upper is Some(n) && exact == n {
    return (limits.upper.unwrap(), passed)
  }
  let text = exact.to_string() + "e" + self.exponent.to_string()
  let corrected = @string.parse_double(text[:]) catch {
    _ => raise MeasurementError("invalid scaled waveform value")
  }
  guard !corrected.is_inf() && !corrected.is_nan() else {
    raise MeasurementError("waveform scaling overflow")
  }
  (corrected, passed)
}

///|
fn wave_points(
  preamble : Exchange,
  block : Exchange,
  encoding : Encoding,
  name : String,
  unit : String,
  limits : Limits,
  results : Array[Sample],
  rigol : Bool,
  spans : Map[String, Millivolts],
  legacy : Bool,
  old_time : Bool,
  original~ : Bool = false,
) -> Unit raise ScpiError {
  guard decode(preamble.request.mode, preamble.bytes[:]) is Line(header) &&
    decode(block.request.mode, block.bytes[:]) is Binary(payload) else {
    raise MeasurementError(name + ": invalid waveform response")
  }
  let fields = header.split(",").to_array()
  guard fields.length() == 10 else {
    raise MeasurementError(name + ": expected a ten-field waveform preamble")
  }
  let width = match encoding {
    U8 | I8 => 1
    _ => 2
  }
  let numbers = []
  for field in fields {
    numbers.push(finite(field, name))
  }
  let format = numbers[0]
  let expected_format = if width == 1 { 0.0 } else { 1.0 }
  guard format == expected_format else {
    raise MeasurementError(
      name + ": waveform format does not match the plan encoding",
    )
  }
  let points = numbers[2]
  guard points > 0.0 &&
    points <= MAX_REPORT_POINTS.to_double() &&
    points.to_int().to_double() == points else {
    raise MeasurementError(name + ": invalid waveform point count")
  }
  let count = points.to_int()
  guard count <= MAX_REPORT_POINTS - results.length() else {
    raise MeasurementError("total report point count exceeds limit")
  }
  guard payload.length() == count * width else {
    raise MeasurementError(
      name + ": preamble and payload point counts do not match",
    )
  }
  let dx = numbers[4]
  let ox = numbers[5]
  let rx = numbers[6]
  let dy = numbers[7]
  let oy = numbers[8]
  let ry = numbers[9]
  guard dx > 0.0 && dy != 0.0 else {
    raise MeasurementError(name + ": invalid waveform increment")
  }
  let axis = TimeAxis::new(dx, ox, rx)
  let scale = WaveScale::new(dy, oy, ry, rigol, limits)
  // Per-waveform cache: at most 256 or 65536 different ADC codes.
  let cache : Map[Int32, (Double, Bool)] = Map([])
  let mut minimum = 65536
  let mut maximum = -32769
  // Only replaying historical archive bytes uses the former rounding window.
  let span = dy.abs() * 65535.0 +
    dy.abs() * ry.abs() +
    (if rigol { dy.abs() * oy.abs() } else { oy.abs() })
  let window = span * 4.0e-15 + 1.0e-319
  for index in 0..<count {
    let offset = index * width
    let a = payload[offset].to_int()
    let raw = match encoding {
      U8 => a
      I8 => if a >= 128 { a - 256 } else { a }
      U16LE => a + 256 * payload[offset + 1].to_int()
      U16BE => a * 256 + payload[offset + 1].to_int()
      I16LE | I16BE => {
        let b = payload[offset + 1].to_int()
        let n = if encoding is I16LE { a + 256 * b } else { a * 256 + b }
        if n >= 32768 {
          n - 65536
        } else {
          n
        }
      }
    }
    let seconds = if old_time {
      (index.to_double() - rx) * dx + ox
    } else {
      axis.seconds(index)
    }
    guard seconds.is_finite() else {
      raise MeasurementError(name + ": waveform scaling overflow")
    }
    minimum = minimum.min(raw)
    maximum = maximum.max(raw)
    let (value, passed) = match cache.get(raw) {
      Some(pair) => pair
      None => {
        let pair = if legacy {
          let old = if rigol {
            (raw.to_double() - oy - ry) * dy
          } else {
            (raw.to_double() - ry) * dy + oy
          }
          guard old.is_finite() else {
            raise MeasurementError(name + ": waveform scaling overflow")
          }
          if !original &&
            (
              (limits.lower is Some(low) && (old - low).abs() <= window) ||
              (limits.upper is Some(high) && (old - high).abs() <= window)
            ) {
            scale.resolve(raw, limits)
          } else {
            (old, limits.contains(old))
          }
        } else {
          scale.resolve(raw, limits)
        }
        cache[raw] = pair
        pair
      }
    }
    results.push({
      step: name,
      index,
      seconds: Some(seconds),
      axis: if old_time {
        None
      } else {
        Some(axis)
      },
      value,
      unit,
      passed,
    })
  }
  // The affine offset cancels exactly, even when it dwarfs the ripple.
  spans[name] = {
    n: scale.gain.abs() * @bigint.BigInt::from_int(maximum - minimum),
    exponent: scale.exponent + mv_unit(unit),
    count: @bigint.BigInt::from_int(1),
  }
}

///|
fn Plan::read_steps(
  self : Plan,
  exchanges : Array[Exchange],
  readings : Array[Sample],
  spans : Map[String, Millivolts],
  legacy : Bool,
  old_time : Bool,
  original~ : Bool = false,
) -> Unit raise ScpiError {
  let mut index = 1 + self.configuration_checks.length()
  for item in self.steps {
    match item.step {
      Scalar(name~, samples~, unit~, limits~, ..) if item.buffered => {
        guard exchanges.get(index) is Some(entry) else { return }
        guard samples <= MAX_REPORT_POINTS - readings.length() else {
          raise MeasurementError("total report point count exceeds limit")
        }
        let values = scalar_list_from(entry, name, samples)
        for sample, value in values {
          readings.push({
            step: name,
            index: sample,
            seconds: None,
            axis: None,
            value,
            unit,
            passed: limits.contains(value),
          })
        }
        index += 1
      }
      Scalar(name~, samples~, unit~, limits~, ..) =>
        for sample in 0..<samples {
          guard exchanges.get(index) is Some(entry) else { return }
          guard readings.length() < MAX_REPORT_POINTS else {
            raise MeasurementError("total report point count exceeds limit")
          }
          let value = scalar_from(entry, name)
          readings.push({
            step: name,
            index: sample,
            seconds: None,
            axis: None,
            value,
            unit,
            passed: limits.contains(value),
          })
          index += 1
        }
      Waveform(name~, encoding~, unit~, limits~, ..) => {
        guard exchanges.get(index) is Some(preamble) &&
          exchanges.get(index + 1) is Some(block) else {
          return
        }
        wave_points(
          preamble,
          block,
          encoding,
          name,
          unit,
          limits,
          readings,
          self.profile is Some(Rigol),
          spans,
          legacy,
          old_time,
          original~,
        )
        index += 2
      }
    }
  }
}

///|
/// Evaluate the trace with no dependency on the instrument or the operating system.
pub fn Plan::evaluate(self : Plan, trace : Trace) -> Report raise ScpiError {
  self.compute(trace, false, false)
}

///|
/// Historical waveform scaling through v0.29.1, only for archive validation.
pub fn Plan::evaluate_original_archive(
  self : Plan,
  trace : Trace,
) -> Report raise ScpiError {
  self.compute(trace, true, true, original=true)
}

///|
/// For byte verification of v0.29.2 reports only.
pub fn Plan::evaluate_legacy_archive(
  self : Plan,
  trace : Trace,
) -> Report raise ScpiError {
  self.compute(trace, true, true)
}

///|
/// Verify a v0.29.3 archive using its historical display time only.
pub fn Plan::evaluate_v293_archive(
  self : Plan,
  trace : Trace,
) -> Report raise ScpiError {
  self.compute(trace, false, true)
}

///|
fn Plan::compute(
  self : Plan,
  trace : Trace,
  legacy : Bool,
  old_time : Bool,
  original~ : Bool = false,
) -> Report raise ScpiError {
  self.verify_trace(trace)
  let spans = Map([])
  let readings = []
  let configuration = []
  let mut identity = None
  let failure = try {
    if trace.exchanges.get(0) is Some(first) {
      identity = Some(
        self.verify_identification(decode(first.request.mode, first.bytes[:])),
      )
      for index in 1..<=self.configuration_checks.length() {
        guard trace.exchanges.get(index) is Some(entry) else { break }
        let response = decode(entry.request.mode, entry.bytes[:])
        let reading = self.configuration_at(index, response).unwrap()
        configuration.push(reading)
        reading.require_match()
      }
      self.read_steps(
        trace.exchanges,
        readings,
        spans,
        legacy,
        old_time,
        original~,
      )
    }
    trace.failure
  } catch {
    error => Some(error.message())
  }
  {
    plan: self.name,
    identity,
    readings,
    failure,
    configuration,
    spans,
    configuration_count: self.configuration_checks.length(),
  }
}

///|
pub fn Report::to_json(self : Report) -> Json {
  let rows = self.readings.map(reading => {
    Json::object(
      Map([
        ("step", Json(reading.step)),
        ("index", Json(reading.index)),
        ("seconds", reading.seconds.map(v => Json(v)).unwrap_or(Json::null())),
        ("value", Json(reading.value)),
        ("unit", Json(reading.unit)),
        ("passed", Json(reading.passed)),
      ]),
    )
  })
  let fields = Map([
    ("plan", Json(self.plan)),
    ("identity", self.identity.map(s => Json(s)).unwrap_or(Json::null())),
    ("status", Json(self.status())),
    ("failure", self.failure.map(s => Json(s)).unwrap_or(Json::null())),
    ("readings", Json::array(rows)),
  ])
  if self.configuration_json() is Some(configuration) {
    fields["configuration"] = configuration
  }
  Json::object(fields)
}

///|
/// Quote a CSV text cell and guard spreadsheet formula prefixes.
pub fn csv_text(value : String) -> String {
  let first = value.trim()
  let spreadsheet_prefix = first.has_prefix("=") ||
    first.has_prefix("+") ||
    first.has_prefix("-") ||
    first.has_prefix("@")
  let cell = StringBuilder()
  cell.write_char('"')
  if spreadsheet_prefix {
    cell.write_char('\'')
  }
  for char in value {
    if char == '"' {
      cell.write_char('"')
    }
    cell.write_char(char)
  }
  cell.write_char('"')
  cell.to_string()
}

///|
pub fn Report::to_csv(self : Report) -> String {
  let result = StringBuilder()
  result.write_string("step,index,seconds,value,unit,passed\n")
  for row in self.readings {
    result.write_string(
      [
        csv_text(row.step),
        row.index.to_string(),
        row.seconds.map(n => n.to_string()).unwrap_or(""),
        row.value.to_string(),
        csv_text(row.unit),
        row.passed.to_string(),
      ].join(","),
    )
    result.write_char('\n')
  }
  result.to_string()
}
