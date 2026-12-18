///|
/// Zero-based positions in the acquisition order, inclusive of both reference checks.
pub struct ScreenWindow {
  opening : Int32
  closing : Int32
  first_sample : Int32
  last_sample : Int32
}

///|
/// Number samples from one. Neighbouring sections share a single reference check.
pub fn screen_windows(
  samples : Int32,
  every : Int32,
) -> Array[ScreenWindow] raise ScpiError {
  guard samples >= 1 && samples <= 32 && every >= 1 && every <= samples else {
    raise PlanError(
      "screen cadence must be between 1 and the sample count (max 32)",
    )
  }
  let windows = []
  let mut start = 0
  let mut first = 1
  while first <= samples {
    let last = if first + every - 1 > samples {
      samples
    } else {
      first + every - 1
    }
    let end = start + last - first + 2
    windows.push({
      opening: start,
      closing: end,
      first_sample: first,
      last_sample: last,
    })
    first = last + 1
    start = end
  }
  windows
}

///|
pub struct IntervalCheck {
  pair : ScreenReference
  opening_delta_mv : Double
  closing_delta_mv : Double
  anchor_failed : Bool
  hold : Bool
}

///|
/// Limit cumulative drift as well as a change between neighbouring checks.
pub fn ScreenLimits::interval(
  self : ScreenLimits,
  anchor : ArrayView[Double],
  opening : ArrayView[Double],
  closing : ArrayView[Double],
) -> IntervalCheck raise ScpiError {
  let pair = self.reference(opening, closing)
  let left = self.reference(anchor, opening)
  let right = self.reference(anchor, closing)
  let anchor_failed = left.before_outside || left.shifted || right.shifted
  {
    pair,
    opening_delta_mv: left.shift_mv,
    closing_delta_mv: right.shift_mv,
    anchor_failed,
    hold: anchor_failed ||
    pair.shifted ||
    pair.before_outside ||
    pair.after_outside,
  }
}
