///|
struct ReadyProof {
  source : String
  layout : String
  plan : @scpi.BenchPlan
  results : Array[@scpi.Readiness]
  digest : String
}

///|
fn ReadyProof::ok(self : ReadyProof) -> Bool {
  self.results.iter().all(r => r.failure is None)
}

///|
fn ReadyProof::summary(self : ReadyProof) -> Json {
  let roles = Map([])
  for i, role in self.plan.roles {
    roles[role.name] = self.results[i].to_json()
  }
  Json::object(
    Map([
      ("sha256", Json(self.digest)),
      ("ready", Json(self.ok())),
      ("roles", Json::object(roles)),
    ]),
  )
}

///|
fn parse_ready(raw : Bytes) -> ReadyProof raise {
  guard raw.length() <= 8388608 else {
    raise UsageError("readiness evidence exceeds 8 MiB")
  }
  let fields = job_fields(
    @json.parse(@utf8.decode(raw[:])[:], reject_duplicate_keys=true),
    ["format", "plan", "layout", "traces"],
    "readiness",
  )
  guard fields["format"] is String("moonscpi-readiness-v1") &&
    fields["plan"] is String(source) &&
    fields["layout"] is String(layout) &&
    fields["traces"] is Object(traces) &&
    @utf8.encode(source[:]).length() <= 262144 &&
    @utf8.encode(layout[:]).length() <= 65536 else {
    raise UsageError("invalid readiness evidence")
  }
  let plan = @scpi.BenchPlan::parse(source[:])
  ignore(plan.bind(layout[:]))
  guard traces.length() == plan.roles.length() else {
    raise UsageError("incorrect readiness role count")
  }
  let results = plan.roles.map(role => {
    guard traces.get(role.name) is Some(value) else {
      raise UsageError("missing readiness role " + role.name)
    }
    role.plan.readiness(@scpi.Trace::parse(value.stringify()[:]))
  })
  { source, layout, plan, results, digest: sha256(raw[:]), }
}

///|
async fn load_ready(file : String, pin : String) -> ReadyProof {
  let raw = read_bytes(file, 8388608)
  guard valid_sha256(pin) && sha256(raw[:]) == pin else {
    raise UsageError("readiness SHA-256 mismatch")
  }
  parse_ready(raw)
}

///|
async fn bench_ready(
  file : String,
  layout_path : String,
  output : String,
  timeout : Int32,
) -> Int32 {
  guard !output.trim().is_empty() && !@fs.exists(output[:]) else {
    raise UsageError("expected new readiness file")
  }
  let source = read_text(file, 262144)
  let layout = read_text(layout_path, 65536)
  let plan = @scpi.BenchPlan::parse(source[:])
  let bindings = plan.bind(layout[:])
  let captures = bench_capture_locked(plan, bindings, [], timeout, audit=true)
  let traces = Map([])
  for c in captures {
    traces[c.role] = c.trace.to_json()
  }
  let raw = json_bytes(
    Json::object(
      Map([
        ("format", Json("moonscpi-readiness-v1")),
        ("plan", Json(source)),
        ("layout", Json(layout)),
        ("traces", Json::object(traces)),
      ]),
    ),
  )
  let result = parse_ready(raw)
  write_file_atomically(output, raw)
  line(result.summary().stringify())
  if result.ok() {
    0
  } else {
    1
  }
}

///|
fn ReadyProof::require_approval(self : ReadyProof) -> Unit raise UsageError {
  guard self.ok() else {
    raise UsageError("failed checks cannot authorize measurement")
  }
}

///|
async fn ready_diff(a : ReadyProof, b : ReadyProof) -> Int32 {
  a.require_approval()
  guard a.source == b.source && a.layout == b.layout else {
    raise UsageError("different readiness plan or layout")
  }
  let changes = []
  for i, role in a.plan.roles {
    let old = a.results[i]
    let current = b.results[i]
    fn record(field : String, before : Json, after : Json) -> Unit {
      if before != after {
        changes.push(
          Json::object(
            Map([
              ("role", Json(role.name)),
              ("field", Json(field)),
              ("before", before),
              ("after", after),
            ]),
          ),
        )
      }
    }
    record(
      "*IDN?",
      old.identity.map(v => Json(v)).unwrap_or(Json::null()),
      current.identity.map(v => Json(v)).unwrap_or(Json::null()),
    )
    for j, setting in old.settings {
      record(
        setting.name,
        setting.value,
        current.settings.get(j).map(s => s.value).unwrap_or(Json::null()),
      )
    }
  }
  line(
    Json::object(
      Map([
        ("baseline_sha256", Json(a.digest)),
        ("current", b.summary()),
        ("changes", Json::array(changes)),
      ]),
    ).stringify(),
  )
  if !b.ok() {
    1
  } else if changes.is_empty() {
    0
  } else {
    2
  }
}

///|
/// Check the acquisition independently against a separately pinned commissioning file.
async fn ready_confirm(a : ReadyProof, path : String) -> Int32 {
  a.require_approval()
  let proof = bench_read_proof(read_bytes(path, MAX_EVIDENCE_BYTES))
  a.check_acquisition(proof)
  line(
    Json::object(
      Map([("baseline_sha256", Json(a.digest)), ("acquisition", proof.json())]),
    ).stringify(),
  )
  proof.report.status
}

///|
fn ReadyProof::check_acquisition(
  a : ReadyProof,
  proof : BenchProof,
) -> Unit raise {
  guard proof.source == @utf8.encode(a.source[:]) &&
    proof.layout == @utf8.encode(a.layout[:]) else {
    raise UsageError("different readiness plan or layout")
  }
  for i, role in a.plan.roles {
    let capture = proof.captures[i]
    let n = role.plan.preflight_count()
    guard capture.role == role.name &&
      capture.trace.exchanges.length() >= n &&
      capture.window is Some(_) else {
      raise UsageError("incomplete acquisition: " + role.name)
    }
    let trace : @scpi.Trace = {
      exchanges: capture.trace.exchanges[:n].to_owned(),
      failure: None,
    }
    let current = role.plan.readiness(trace)
    guard current.failure is None else {
      raise UsageError("unverified role: " + role.name)
    }
    for j, setting in current.settings {
      a.results[i].check_setting(j, setting)
    }
  }
}
