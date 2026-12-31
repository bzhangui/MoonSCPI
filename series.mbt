///|
pub struct SeriesStats {
  mean_mv : Double
  stddev_mv : Double
  min_mv : Double
  max_mv : Double
  min_round : Int32
  max_round : Int32
  span_mv : Double
  drift_mv : Double
}

///|
/// Sample deviation uses n-1. Ties identify the earliest occurrence.
pub fn series_statistics(
  values : ArrayView[Double],
) -> SeriesStats raise ScpiError {
  guard values.length() >= 2 && values.length() <= 128 else {
    raise PlanError("series requires 2..128 observations")
  }
  let mut mean = 0.0
  let mut m2 = 0.0
  let mut lo = 0
  let mut hi = 0
  for i, x in values {
    guard x.is_finite() else {
      raise MeasurementError("nonfinite series observation")
    }
    if x < values[lo] {
      lo = i
    }
    if x > values[hi] {
      hi = i
    }
    let delta = x - mean
    mean += delta / (i + 1).to_double()
    m2 += delta * (x - mean)
  }
  let stddev = (m2 / (values.length() - 1).to_double()).sqrt()
  let span = values[hi] - values[lo]
  guard mean.is_finite() && span.is_finite() && stddev.is_finite() else {
    raise MeasurementError("series statistics overflow")
  }
  {
    mean_mv: mean,
    stddev_mv: stddev,
    min_mv: values[lo],
    max_mv: values[hi],
    min_round: lo + 1,
    max_round: hi + 1,
    span_mv: span,
    drift_mv: values[values.length() - 1] - values[0],
  }
}

///|
priv struct SeriesLimit {
  name : String
  span : Double
  drift : Double
  deviation : Double
}

///|
pub struct SeriesPolicy {
  board : String
  rounds : Int32
  interval_ms : Int32
  priv limits : Array[SeriesLimit]
}

///|
pub fn BenchPlan::series_policy(
  self : BenchPlan,
  text : StringView,
) -> SeriesPolicy raise ScpiError {
  let raw = @json.parse(
    text,
    reject_duplicate_keys=true,
    preserve_number_repr=true,
  ) catch {
    e => raise PlanError(e.to_string())
  }
  let root = object(raw, "series")
  known(root, ["format", "board", "rounds", "interval_ms", "limits"], "series")
  let board = required_text(root, "board", "series")
  guard root.get("format") is Some(String("moonscpi-series-v1")) &&
    board.length() <= 64 &&
    board.iter().all(c => is_id_char(c) || c == '-' || c == '_') &&
    optional_bound(root, "rounds", "series") is Some(count) &&
    count >= 2 &&
    count <= 128 &&
    count.to_int().to_double() == count &&
    optional_bound(root, "interval_ms", "series") is Some(interval) &&
    interval >= 0 &&
    interval <= 60000 &&
    interval.to_int().to_double() == interval &&
    root.get("limits") is Some(Object(items)) &&
    items.length() == self.metrics.length() else {
    raise PlanError("invalid series board, rounds, interval or metric count")
  }
  let limits = self.metrics.map(metric => {
    guard items.get(metric.name) is Some(row) else {
      raise PlanError("missing series limit: " + metric.name)
    }
    let fields = object(row, metric.name)
    known(
      fields,
      ["max_span_mv", "max_abs_drift_mv", "max_stddev_mv"],
      metric.name,
    )
    fn bound(key : String) -> Double raise ScpiError {
      guard optional_bound(fields, key, metric.name) is Some(n) && n >= 0 else {
        raise PlanError("missing or negative " + key)
      }
      n
    }
    {
      name: metric.name,
      span: bound("max_span_mv"),
      drift: bound("max_abs_drift_mv"),
      deviation: bound("max_stddev_mv"),
    }
  })
  { board, rounds: count.to_int(), interval_ms: interval.to_int(), limits, }
}

///|
pub fn SeriesPolicy::same_run(
  self : SeriesPolicy,
  other : SeriesPolicy,
) -> Bool {
  self.board == other.board &&
  self.rounds == other.rounds &&
  self.interval_ms == other.interval_ms
}

///|
/// Evaluate complete, ordered readings only. Retain individual round failures separately.
pub fn SeriesPolicy::judge(
  self : SeriesPolicy,
  values : Map[String, Array[Double]],
) -> (Bool, Json) raise ScpiError {
  guard values.length() == self.limits.length() else {
    raise MeasurementError("unexpected series metrics")
  }
  let rows = []
  let mut passed = true
  for rule in self.limits {
    guard values.get(rule.name) is Some(xs) && xs.length() == self.rounds else {
      raise MeasurementError("incomplete series: " + rule.name)
    }
    let s = series_statistics(xs[:])
    let failed = []
    if s.span_mv > rule.span + 1.0e-9 {
      failed.push(Json("span"))
    }
    if s.drift_mv.abs() > rule.drift + 1.0e-9 {
      failed.push(Json("drift"))
    }
    if s.stddev_mv > rule.deviation + 1.0e-9 {
      failed.push(Json("stddev"))
    }
    if !failed.is_empty() {
      passed = false
    }
    rows.push(
      Json::object(
        Map([
          ("metric", Json(rule.name)),
          ("mean_mv", Json(s.mean_mv)),
          ("stddev_mv", Json(s.stddev_mv)),
          ("span_mv", Json(s.span_mv)),
          ("drift_mv", Json(s.drift_mv)),
          ("min_mv", Json(s.min_mv)),
          ("max_mv", Json(s.max_mv)),
          ("min_round", Json(s.min_round)),
          ("max_round", Json(s.max_round)),
          ("failed", Json::array(failed)),
        ]),
      ),
    )
  }
  (passed, Json::array(rows))
}
