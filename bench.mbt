///|
pub struct BenchRole {
  name : String
  plan : Plan
}

///|
priv struct BenchInput {
  role : String
  step : String
}

///|
priv enum BenchOperation {
  Drop(BenchInput, BenchInput)
  Ripple(BenchInput)
}

///|
priv struct BenchMetric {
  name : String
  operation : BenchOperation
  max_mv : Double
  tolerance_mv : Double
}

///|
pub struct BenchPlan {
  name : String
  roles : Array[BenchRole]
  max_window_ms : Int32
  stability : Stability?
  priv metrics : Array[BenchMetric]
}

///|
pub(all) struct CaptureWindow {
  started_ms : Int64
  finished_ms : Int64
}

///|
pub(all) struct BenchCapture {
  role : String
  trace : Trace
  window : CaptureWindow?
}

///|
pub struct BenchMeasurement {
  name : String
  value_mv : Double?
  status : Int32
  reason : String?
  priv sources : Array[BenchInput]
  priv exact_mv : Millivolts?
}

///|
pub struct BenchReport {
  name : String
  status : Int32
  measurements : Array[BenchMeasurement]
  priv roles : Array[(BenchCapture, Report)]
}

///|
fn bench_input(
  item : Json,
  path : String,
  roles : Map[String, Plan],
  waveform : Bool,
) -> BenchInput raise ScpiError {
  let data = object(item, path)
  known(data, ["role", "step"], path)
  let role = required_text(data, "role", path)
  let step = required_text(data, "step", path)
  guard roles.get(role) is Some(plan) &&
    plan.steps
    .iter()
    .any(item => {
      match item.step {
        Scalar(name~, unit~, ..) if !waveform =>
          name == step && (unit == "V" || unit == "mV")
        Waveform(name~, unit~, ..) if waveform =>
          name == step && (unit == "V" || unit == "mV")
        _ => false
      }
    }) else {
    raise PlanError(path + " must identify a voltage step of the required kind")
  }
  { role, step, }
}

///|
pub fn BenchPlan::parse(text : StringView) -> BenchPlan raise ScpiError {
  let value = @json.parse(
    text,
    reject_duplicate_keys=true,
    preserve_number_repr=true,
  ) catch {
    error => raise PlanError(error.to_string())
  }
  BenchPlan::from_tree(value)
}

///|
fn BenchPlan::from_tree(value : Json) -> BenchPlan raise ScpiError {
  let fields = object(value, "bench plan")
  known(
    fields,
    ["format", "name", "roles", "metrics", "max_window_ms", "stability"],
    "bench plan",
  )
  guard fields.get("format") is Some(String("moonscpi-bench-plan-v1")) &&
    fields.get("roles") is Some(Object(role_entries)) &&
    role_entries.length() >= 2 &&
    role_entries.length() <= 8 &&
    fields.get("metrics") is Some(Array(metric_entries)) &&
    metric_entries.length() >= 1 &&
    metric_entries.length() <= 16 &&
    optional_timeout(fields, "max_window_ms", "bench plan", 3600000)
    is Some(max_window_ms) else {
    raise PlanError(
      "expected a bench plan v1 with 2..8 roles, 1..16 metrics and max_window_ms",
    )
  }
  let mapped : Map[String, Plan] = Map([])
  let roles : Array[BenchRole] = []
  for name, source in role_entries {
    guard name.length() <= 32 &&
      name.iter().next() is Some(first) &&
      is_id_char(first) &&
      name.iter().all(c => is_id_char(c) || c == '-' || c == '_') &&
      !roles.iter().any(role => role.name.to_lower() == name.to_lower()) else {
      raise PlanError("invalid or duplicate bench role: " + name)
    }
    let plan = Plan::from_tree(source)
    guard plan.expected_idn is Some(_) ||
      plan.expected_idn_prefix is Some(_) ||
      plan.profile is Some(_) else {
      raise PlanError(
        "bench role requires an instrument identity condition: " + name,
      )
    }
    mapped[name] = plan
    roles.push({ name, plan, })
  }
  let metrics : Array[BenchMetric] = []
  for index, entry in metric_entries {
    let path = "bench metrics[" + index.to_string() + "]"
    let metric = object(entry, path)
    let name = required_text(metric, "name", path)
    guard !metrics.iter().any(existing => existing.name == name) &&
      optional_bound(metric, "max_mv", path) is Some(max_mv) &&
      max_mv >= 0.0 &&
      optional_bound(metric, "tolerance_mv", path) is Some(tolerance_mv) &&
      tolerance_mv >= 0.0 else {
      raise PlanError(
        path + " requires a unique name and nonnegative millivolt limits",
      )
    }
    let operation = match metric.get("kind") {
      Some(String("voltage-drop")) => {
        known(
          metric,
          ["name", "kind", "supply", "load", "max_mv", "tolerance_mv"],
          path,
        )
        let left = bench_input(
          metric.get("supply").unwrap_or(Json::null()),
          path + ".supply",
          mapped,
          false,
        )
        let right = bench_input(
          metric.get("load").unwrap_or(Json::null()),
          path + ".load",
          mapped,
          false,
        )
        guard left.role != right.role else {
          raise PlanError(path + " must use two different roles")
        }
        Drop(left, right)
      }
      Some(String("peak-to-peak")) => {
        known(
          metric,
          ["name", "kind", "source", "max_mv", "tolerance_mv"],
          path,
        )
        Ripple(
          bench_input(
            metric.get("source").unwrap_or(Json::null()),
            path + ".source",
            mapped,
            true,
          ),
        )
      }
      _ => raise PlanError(path + ".kind must be voltage-drop or peak-to-peak")
    }
    metrics.push({ name, operation, max_mv, tolerance_mv, })
  }
  {
    name: required_text(fields, "name", "bench plan"),
    roles,
    max_window_ms,
    stability: read_stability(fields.get("stability"), roles),
    metrics,
  }
}

///|
/// Bind each role to one distinct endpoint. Multiple work orders may share an endpoint.
pub fn BenchPlan::bind(
  self : BenchPlan,
  text : StringView,
) -> Array[Board] raise ScpiError {
  let value = @json.parse(text, reject_duplicate_keys=true) catch {
    error => raise PlanError(error.to_string())
  }
  let layout = object(value, "bench layout")
  known(layout, ["format", "roles"], "bench layout")
  guard layout.get("format") is Some(String("moonscpi-bench-layout-v1")) &&
    layout.get("roles") is Some(Object(bindings)) &&
    bindings.length() == self.roles.length() else {
    raise PlanError("expected one bench layout endpoint per plan role")
  }
  let endpoints = Map([])
  let bindings = self.roles.map(role => {
    guard bindings.get(role.name) is Some(item) else {
      raise PlanError("missing bench role: " + role.name)
    }
    let endpoint = parse_endpoint(item)
    guard endpoint.script is None else {
      raise PlanError("offline transport cannot replace a bench role")
    }
    let board : Board = {
      id: role.name,
      host: endpoint.host,
      port: endpoint.port,
      endpoint,
    }
    let key = endpoint.key()
    guard !endpoints.contains(key) else {
      raise PlanError("duplicate bench endpoint: " + role.name)
    }
    endpoints[key] = true
    board
  })
  bindings
}

///|
fn volts(row : Sample) -> Double {
  if row.unit == "mV" {
    row.value / 1000.0
  } else {
    row.value
  }
}

///|
fn bench_voltages(
  source : BenchInput,
  measured : Map[String, (BenchCapture, Report)],
) -> (CaptureWindow, Array[Sample])? {
  guard measured.get(source.role) is Some((capture, report)) &&
    capture.window is Some(window) &&
    report.status() != 1 else {
    return None
  }
  let volts = report.readings.filter(row => row.step == source.step)
  if volts.is_empty() {
    None
  } else {
    Some((window, volts))
  }
}

///|
fn bench_mean(values : Array[Double]) -> Double {
  values.fold(init=0.0, (total, value) => {
    total + value / values.length().to_double()
  })
}

///|
fn BenchMetric::measure(
  self : BenchMetric,
  measured : Map[String, (BenchCapture, Report)],
  max_window_ms : Int32,
  legacy : Bool,
) -> BenchMeasurement {
  let sources = match self.operation {
    Drop(left, right) => [left, right]
    Ripple(source) => [source]
  }
  let result = match self.operation {
    Drop(left, right) =>
      match (bench_voltages(left, measured), bench_voltages(right, measured)) {
        (Some((a, supply)), Some((b, load))) => {
          let start = if a.started_ms < b.started_ms {
            a.started_ms
          } else {
            b.started_ms
          }
          let finish = if a.finished_ms > b.finished_ms {
            a.finished_ms
          } else {
            b.finished_ms
          }
          if finish - start > max_window_ms.to_int64() {
            Err("capture_window_exceeded")
          } else if legacy {
            Ok(
              (
                Some(
                  (bench_mean(supply.map(volts)) - bench_mean(load.map(volts))).abs() *
                  1000.0,
                ),
                None,
              ),
            )
          } else {
            let exact = mean_mv(supply).distance(mean_mv(load))
            Ok((exact.display(), Some(exact)))
          }
        }
        _ => Err("missing_measurement")
      }
    Ripple(source) =>
      match bench_voltages(source, measured) {
        Some((window, values)) if values.length() >= 2 =>
          if window.finished_ms - window.started_ms > max_window_ms.to_int64() {
            Err("capture_window_exceeded")
          } else if !legacy {
            let exact = measured[source.role].1.spans[source.step]
            Ok((exact.display(), Some(exact)))
          } else {
            let values = values.map(volts)
            let mut low = values[0]
            let mut high = low
            for value in values {
              if value < low {
                low = value
              }
              if value > high {
                high = value
              }
            }
            Ok((Some((high - low) * 1000.0), None))
          }
        _ => Err("missing_measurement")
      }
  }
  let (value_mv, exact_mv, status, reason) = match result {
    Ok((Some(value), exact)) if value.is_finite() => {
      let exceeded = match exact {
        Some(v) => v.exceeds(self.max_mv)
        None => value > self.max_mv
      }
      (Some(value), exact, if exceeded { 2 } else { 0 }, None)
    }
    Ok(_) => (None, None, 1, Some("non_finite_measurement"))
    Err(reason) => (None, None, 1, Some(reason))
  }
  { name: self.name, sources, value_mv, exact_mv, status, reason, }
}

///|
pub fn BenchPlan::evaluate(
  self : BenchPlan,
  captures : Array[BenchCapture],
) -> BenchReport raise ScpiError {
  self.compute(captures, false, false)
}

///|
/// For byte verification of bench evidence archived before 0.29.3 only.
pub fn BenchPlan::evaluate_legacy_archive(
  self : BenchPlan,
  captures : Array[BenchCapture],
) -> BenchReport raise ScpiError {
  self.compute(captures, true, true)
}

///|
/// Verify a v0.29.3 archive using its historical display time only.
pub fn BenchPlan::evaluate_v293_archive(
  self : BenchPlan,
  captures : Array[BenchCapture],
) -> BenchReport raise ScpiError {
  self.compute(captures, false, true)
}

///|
fn BenchPlan::compute(
  self : BenchPlan,
  captures : Array[BenchCapture],
  legacy : Bool,
  old_time : Bool,
) -> BenchReport raise ScpiError {
  guard captures.length() == self.roles.length() else {
    raise TraceError("missing bench role capture")
  }
  let roles = []
  let mut all_ready = true
  for index, role in self.roles {
    let capture = captures[index]
    guard capture.role == role.name else {
      raise TraceError("bench role capture order mismatch")
    }
    let report = role.plan.compute(capture.trace, legacy, old_time)
    if report.identity is None ||
      report.configuration.length() != role.plan.preflight_count() - 1 ||
      report.configuration.iter().any(row => row.failure is Some(_)) {
      all_ready = false
    }
    let has_measurement = capture.trace.exchanges.length() >
      role.plan.preflight_count()
    if capture.window is Some(window) {
      guard window.started_ms >= 0L &&
        window.finished_ms >= window.started_ms &&
        window.finished_ms <= 86400000L &&
        capture.trace.exchanges.length() >= role.plan.preflight_count() else {
        raise TraceError("invalid capture window for " + role.name)
      }
    } else if has_measurement {
      raise TraceError("missing capture window for " + role.name)
    }
    roles.push((capture, report))
  }
  guard all_ready || !captures.iter().any(capture => capture.window is Some(_)) else {
    raise TraceError(
      "measurement started before all bench roles passed preflight",
    )
  }
  let measured = Map::from_array(roles.map(pair => (pair.0.role, pair)))
  let measurements = self.metrics.map(metric => {
    metric.measure(measured, self.max_window_ms, legacy)
  })
  let statuses = roles.map(pair => pair.1.status())
  let status = if statuses.contains(1) ||
    measurements.iter().any(row => row.status == 1) {
    1
  } else if statuses.contains(2) ||
    measurements.iter().any(row => row.status == 2) {
    2
  } else {
    0
  }
  { name: self.name, status, roles, measurements, }
}

///|
fn bench_optional_value(value : Double?) -> Json {
  value.map(number => Json(number)).unwrap_or(Json::null())
}

///|
pub fn BenchReport::to_json(self : BenchReport) -> Json {
  let roles = self.roles.map(pair => {
    let (capture, report) = pair
    Json::object(
      Map([
        ("role", Json(capture.role)),
        (
          "window",
          capture.window.map(window => window.to_json()).unwrap_or(Json::null()),
        ),
        ("report", report.to_json()),
      ]),
    )
  })
  let metrics = self.measurements.map(row => {
    Json::object(
      Map([
        ("name", Json(row.name)),
        ("value_mv", bench_optional_value(row.value_mv)),
        ("status", Json(row.status)),
        ("reason", row.reason.map(text => Json(text)).unwrap_or(Json::null())),
        (
          "sources",
          Json::array(
            row.sources.map(source => {
              Json::object(
                Map([("role", Json(source.role)), ("step", Json(source.step))]),
              )
            }),
          ),
        ),
      ]),
    )
  })
  Json::object(
    Map([
      ("name", Json(self.name)),
      ("status", Json(self.status)),
      ("roles", Json::array(roles)),
      ("metrics", Json::array(metrics)),
    ]),
  )
}

///|
fn CaptureWindow::to_json(self : CaptureWindow) -> Json {
  Json::object(
    Map([
      ("started_ms", Json(self.started_ms.to_double())),
      ("finished_ms", Json(self.finished_ms.to_double())),
    ]),
  )
}

///|
pub fn BenchCapture::to_json(self : BenchCapture) -> Json {
  Json::object(
    Map([
      ("role", Json(self.role)),
      ("trace", self.trace.to_json()),
      (
        "window",
        self.window.map(window => window.to_json()).unwrap_or(Json::null()),
      ),
    ]),
  )
}

///|
pub fn BenchCapture::parse(source : StringView) -> BenchCapture raise ScpiError {
  let parsed = @json.parse(source, reject_duplicate_keys=true) catch {
    error => raise TraceError(error.to_string())
  }
  guard parsed is Object(fields) &&
    fields.length() == 3 &&
    fields.get("role") is Some(String(role)) &&
    fields.get("trace") is Some(value) else {
    raise TraceError("invalid bench capture")
  }
  let window = match fields.get("window") {
    Some(Null) => None
    Some(Object(fields)) if fields.length() == 2 &&
      fields.get("started_ms") is Some(Number(start, repr=_)) &&
      fields.get("finished_ms") is Some(Number(finish, repr=_)) &&
      start >= 0.0 &&
      finish >= start &&
      finish <= 86400000.0 &&
      start == start.to_int64().to_double() &&
      finish == finish.to_int64().to_double() =>
      Some({ started_ms: start.to_int64(), finished_ms: finish.to_int64(), })
    _ => raise TraceError("invalid bench capture time window")
  }
  { role, trace: Trace::parse(value.stringify()[:]), window, }
}

///|
/// Both reports must come from this bench plan. Insufficient evidence has priority.
pub fn BenchPlan::compare(
  self : BenchPlan,
  baseline : BenchReport,
  current : BenchReport,
) -> (Int32, Json) raise ScpiError {
  for report in [baseline, current] {
    guard report.roles.map(pair => pair.0.role) ==
      self.roles.map(role => role.name) &&
      report.measurements.map(row => row.name) ==
      self.metrics.map(metric => metric.name) else {
      raise TraceError("bench report does not match the comparison plan")
    }
  }
  // Archive verification above the library boundary checks the old bytes.
  // Never use a rounded legacy value in a new tolerance decision.
  fn current_precision(r : BenchReport) -> BenchReport raise ScpiError {
    if r.measurements
      .iter()
      .any(m => m.value_mv is Some(_) && m.exact_mv is None) {
      self.evaluate(r.roles.map(pair => pair.0))
    } else {
      r
    }
  }
  let baseline = current_precision(baseline)
  let current = current_precision(current)
  let configuration = []
  for index, role in self.roles {
    let before = baseline.roles[index].1
    let after = current.roles[index].1
    if before.configuration_issue(after) is Some((reason, fields)) {
      configuration.push(
        Json::object(
          Map([
            ("role", Json(role.name)),
            ("reason", Json(reason)),
            ("fields", Json::array(fields.map(value => Json(value)))),
          ]),
        ),
      )
    } else if before.identity is Some(_) &&
      after.identity is Some(_) &&
      before.identity != after.identity {
      configuration.push(
        Json::object(
          Map([("role", Json(role.name)), ("reason", Json("identity_changed"))]),
        ),
      )
    }
  }
  let metric_changes = []
  let mut status = 0
  let reason = if !configuration.is_empty() {
    status = 1
    "configuration_incomparable"
  } else if baseline.status != 0 || current.status == 1 {
    status = 1
    "insufficient_evidence"
  } else {
    for index, metric in self.metrics {
      let before = baseline.measurements[index]
      let after = current.measurements[index]
      if before.value_mv is Some(old) &&
        after.value_mv is Some(new_value) &&
        (
          (match (before.exact_mv, after.exact_mv) {
            (Some(a), Some(b)) => a.distance(b).exceeds(metric.tolerance_mv)
            _ =>
              raise TraceError("missing exact measurement for bench comparison")
          }) ||
          before.status != after.status
        ) {
        metric_changes.push(
          Json::object(
            Map([
              ("name", Json(metric.name)),
              ("baseline_mv", Json(old)),
              ("current_mv", Json(new_value)),
              ("tolerance_mv", Json(metric.tolerance_mv)),
            ]),
          ),
        )
      }
    }
    if current.status == 2 || !metric_changes.is_empty() {
      status = 2
      "measurement_regression"
    } else {
      "passed"
    }
  }
  (
    status,
    Json::object(
      Map([
        ("status", Json(status)),
        ("reason", Json(reason)),
        ("configuration", Json::array(configuration)),
        ("metrics", Json::array(metric_changes)),
      ]),
    ),
  )
}
