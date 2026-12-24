///|
/// Compare two series policies independently of the board serial.
pub fn SeriesPolicy::same_conditions(
  self : SeriesPolicy,
  other : SeriesPolicy,
) -> Bool {
  guard self.rounds == other.rounds &&
    self.interval_ms == other.interval_ms &&
    self.limits.length() == other.limits.length() else {
    return false
  }
  for i, a in self.limits {
    let b = other.limits[i]
    if a.name != b.name ||
      a.span != b.span ||
      a.drift != b.drift ||
      a.deviation != b.deviation {
      return false
    }
  }
  true
}

///|
pub struct ScreenLimits {
  target_mv : Double
  max_bias_mv : Double
  max_shift_mv : Double
  max_mean_delta_mv : Double
  max_peak_delta_mv : Double
  max_noise_increase_mv : Double
}

///|
pub fn ScreenLimits::parse(value : Json) -> ScreenLimits raise ScpiError {
  let fields = object(value, "screen limits")
  known(
    fields,
    [
      "target_mv", "max_bias_mv", "max_shift_mv", "max_mean_delta_mv", "max_peak_delta_mv",
      "max_noise_increase_mv",
    ],
    "screen limits",
  )
  fn bound(key : String) -> Double raise ScpiError {
    guard optional_bound(fields, key, "screen") is Some(v) &&
      (key == "target_mv" || v >= 0) else {
      raise PlanError("missing or negative screen limit " + key)
    }
    v
  }
  {
    target_mv: bound("target_mv"),
    max_bias_mv: bound("max_bias_mv"),
    max_shift_mv: bound("max_shift_mv"),
    max_mean_delta_mv: bound("max_mean_delta_mv"),
    max_peak_delta_mv: bound("max_peak_delta_mv"),
    max_noise_increase_mv: bound("max_noise_increase_mv"),
  }
}

///|
/// A per-metric check on two independent runs of the same reference board.
pub struct ScreenReference {
  before_mv : Double
  after_mv : Double
  center_mv : Double
  shift_mv : Double
  noise_mv : Double
  before_outside : Bool
  after_outside : Bool
  shifted : Bool
  priv count : Int32
  priv limits : ScreenLimits
}

///|
pub fn ScreenLimits::reference(
  self : ScreenLimits,
  before : ArrayView[Double],
  after : ArrayView[Double],
) -> ScreenReference raise ScpiError {
  guard before.length() == after.length() else {
    raise MeasurementError("unmatched reference sizes")
  }
  let a = series_statistics(before)
  let b = series_statistics(after)
  let shift = b.mean_mv - a.mean_mv
  let center = a.mean_mv / 2 + b.mean_mv / 2
  guard shift.is_finite() &&
    (a.mean_mv - self.target_mv).is_finite() &&
    (b.mean_mv - self.target_mv).is_finite() else {
    raise MeasurementError("reference overflow")
  }
  {
    before_mv: a.mean_mv,
    after_mv: b.mean_mv,
    center_mv: center,
    shift_mv: shift,
    noise_mv: if a.stddev_mv > b.stddev_mv {
      a.stddev_mv
    } else {
      b.stddev_mv
    },
    before_outside: (a.mean_mv - self.target_mv).abs() >
    self.max_bias_mv + 1.0e-9,
    after_outside: (b.mean_mv - self.target_mv).abs() >
    self.max_bias_mv + 1.0e-9,
    shifted: shift.abs() > self.max_shift_mv + 1.0e-9,
    count: before.length(),
    limits: self,
  }
}

///|
pub struct ScreenDelta {
  mean_mv : Double
  mean_delta_mv : Double
  peak_delta_mv : Double
  peak_round : Int32
  noise_increase_mv : Double
  failed : Array[String]
}

///|
/// Keep the signed excursion and the first round with the largest absolute excursion.
pub fn ScreenReference::compare(
  self : ScreenReference,
  readings : ArrayView[Double],
) -> ScreenDelta raise ScpiError {
  guard !self.before_outside && !self.after_outside && !self.shifted else {
    raise MeasurementError("reference outside limits")
  }
  guard readings.length() == self.count else {
    raise MeasurementError("unmatched sample size")
  }
  let stats = series_statistics(readings)
  let mean = stats.mean_mv - self.center_mv
  let noise = stats.stddev_mv - self.noise_mv
  let mut peak = 0.0
  let mut index = 1
  for i, x in readings {
    let delta = x - self.center_mv
    guard delta.is_finite() else {
      raise MeasurementError("screen delta overflow")
    }
    if delta.abs() > peak.abs() {
      peak = delta
      index = i + 1
    }
  }
  let failed = []
  if screen_over(mean.abs(), self.limits.max_mean_delta_mv) {
    failed.push("mean")
  }
  if screen_over(peak.abs(), self.limits.max_peak_delta_mv) {
    failed.push("peak")
  }
  if screen_over(noise, self.limits.max_noise_increase_mv) {
    failed.push("noise")
  }
  {
    mean_mv: stats.mean_mv,
    mean_delta_mv: mean,
    peak_delta_mv: peak,
    peak_round: index,
    noise_increase_mv: noise,
    failed,
  }
}
