///|
/// Signed delta and remaining headroom in millivolts. WATCH is advisory.
/// For noise, improvements do not consume the allowed increase.
pub struct ScreenMargin {
  rule : String
  delta_mv : Double
  limit_mv : Double
  remaining_mv : Double
  level : String
  peak_round : Int32?
}

///|
fn screen_over(used : Double, limit : Double) -> Bool {
  used > limit + 1.0e-9
}

///|
fn screen_margin(
  rule : String,
  delta : Double,
  limit : Double,
  peak_round : Int32?,
) -> ScreenMargin raise ScpiError {
  guard delta.is_finite() && limit.is_finite() && limit >= 0 else {
    raise MeasurementError("invalid screening margin")
  }
  let used = if rule == "noise" && delta < 0 { 0.0 } else { delta.abs() }
  let level = if screen_over(used, limit) {
    "OVER"
  } else if limit > 0 && used > 0 && used + limit * 1.0e-12 >= limit * 0.9 {
    "WATCH"
  } else {
    "OK"
  }
  let remaining = limit - used
  {
    rule,
    delta_mv: delta,
    limit_mv: limit,
    remaining_mv: if level != "OVER" && remaining < 0 {
      0.0
    } else {
      remaining
    },
    level,
    peak_round,
  }
}

///|
/// Apply the same limits used by ScreenReference::compare. The caller must
/// supply a closed, valid reference interval. Equal peaks select the first round.
pub fn ScreenReference::margins(
  self : ScreenReference,
  readings : ArrayView[Double],
) -> Array[ScreenMargin] raise ScpiError {
  let delta = self.compare(readings)
  self.delta_margins(delta)
}

///|
fn ScreenReference::delta_margins(
  self : ScreenReference,
  delta : ScreenDelta,
) -> Array[ScreenMargin] raise ScpiError {
  [
    screen_margin(
      "mean",
      delta.mean_delta_mv,
      self.limits.max_mean_delta_mv,
      None,
    ),
    screen_margin(
      "peak",
      delta.peak_delta_mv,
      self.limits.max_peak_delta_mv,
      Some(delta.peak_round),
    ),
    screen_margin(
      "noise",
      delta.noise_increase_mv,
      self.limits.max_noise_increase_mv,
      None,
    ),
  ]
}
