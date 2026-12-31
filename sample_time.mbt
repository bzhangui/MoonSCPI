///|
/// Measured point. Display seconds are rounded, but the shared time axis
/// retains the preamble's decimal increment, origin and reference.
pub struct Sample {
  step : String
  index : Int32
  seconds : Double?
  value : Double
  unit : String
  passed : Bool
  priv axis : TimeAxis?
}

///|
/// Compare both evaluated samples and manually constructed readings.
pub trait SampleSource {
  fn as_sample(Self) -> Sample
}

///|
pub impl SampleSource for Reading with fn as_sample(self) {
  {
    step: self.step,
    index: self.index,
    seconds: self.seconds,
    value: self.value,
    unit: self.unit,
    passed: self.passed,
    axis: None,
  }
}

///|
pub impl SampleSource for Sample with fn as_sample(self) {
  self
}

///|
priv struct TimeAxis {
  first : @bigint.BigInt
  increment : @bigint.BigInt
  exponent : Int32
  divisor : Double?
}

///|
fn TimeAxis::new(dx : Double, ox : Double, rx : Double) -> TimeAxis {
  let scale = WaveScale::new(dx, ox, rx, false, { lower: None, upper: None, })
  // A quotient of two exactly representable integers needs only one rounding.
  let divisor = if scale.exponent >= -15 && scale.exponent <= 0 {
    Some(
      decimal_align(@bigint.BigInt::from_int(1), 0, scale.exponent).to_double(),
    )
  } else {
    None
  }
  {
    first: scale.offset,
    increment: scale.gain,
    exponent: scale.exponent,
    divisor,
  }
}

///|
fn TimeAxis::at(self : TimeAxis, i : Int32) -> @bigint.BigInt {
  self.first + self.increment * @bigint.BigInt::from_int(i)
}

///|
fn TimeAxis::seconds(self : TimeAxis, i : Int32) -> Double raise ScpiError {
  let n = self.at(i)
  if self.divisor is Some(divisor) {
    let x = n.to_double()
    if x.abs() < 9007199254740992.0 {
      return x / divisor
    }
  }
  let text = n.to_string() + "e" + self.exponent.to_string()
  @string.parse_double(text[:]) catch {
    _ => raise MeasurementError("invalid waveform time")
  }
}

///|
fn Sample::same_time(self : Sample, other : Sample) -> Bool {
  guard self.axis is Some(a) && other.axis is Some(b) else {
    return self.seconds == other.seconds
  }
  if a.exponent == b.exponent &&
    a.first == b.first &&
    a.increment == b.increment {
    return self.index == other.index
  }
  let e = a.exponent.min(b.exponent)
  decimal_align(a.at(self.index), a.exponent, e) ==
  decimal_align(b.at(other.index), b.exponent, e)
}

///|
/// Export the displayed fields for consumers that explicitly require Reading.
/// Keep Sample itself when comparing waveform timing.
pub fn Sample::to_reading(self : Sample) -> Reading {
  {
    step: self.step,
    index: self.index,
    seconds: self.seconds,
    value: self.value,
    unit: self.unit,
    passed: self.passed,
  }
}
