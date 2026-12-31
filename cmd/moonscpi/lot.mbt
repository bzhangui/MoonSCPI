///|
/// The workspace stores the approved inputs. No mutable cursor or operator-edited CSV
/// is used as the authority for the next board.
struct LotSetup {
  raw : Json
  plan : ScreenPlan
  ready : Bytes
  baseline : ReadyProof
  policy : @scpi.SeriesPolicy
  plan_pin : String
  template_pin : String
  earliest : Double
}

///|
fn lot_setup(
  ready : Bytes,
  plan_bytes : Bytes,
  rules : Bytes,
  earliest : Double,
) -> LotSetup raise {
  let raw = @json.parse(
    @utf8.decode(plan_bytes[:], ignore_bom=true)[:],
    reject_duplicate_keys=true,
    preserve_number_repr=true,
  )
  let plan = screen_plan(raw)
  guard !plan.windows.is_empty() &&
    raw is Object(fields) &&
    (
      fields.contains("retest_of") ||
      fields.contains("recovery_of") ||
      fields.contains("confirmation_of")
    ) ==
    (earliest > 0.0) &&
    earliest.is_finite() &&
    earliest >= 0.0 else {
    raise UsageError(
      "lot requires a v2 plan; use lot-retest, lot-confirm-start or lot-recover for a linked plan",
    )
  }
  let baseline = parse_ready(ready)
  let template = SeriesRun::new(baseline, rules)
  guard template.policy.rules_for(plan.boards[0]) is Object(f) &&
    f["limits"] is Object(limits) &&
    limits.length() == plan.limits.length() &&
    limits.keys().all(name => plan.limits.contains(name)) else {
    raise UsageError("screen metrics mismatch")
  }
  {
    raw,
    plan,
    ready,
    baseline,
    policy: template.policy,
    plan_pin: sha256(plan_bytes[:]),
    template_pin: template.rules_hash,
    earliest,
  }
}

///|
async fn pinned_lot_file(file : String, pin : String, limit : Int32) -> Bytes {
  let bytes = read_bytes(file, limit)
  guard sha256(bytes[:]) == pin else {
    raise UsageError("lot input SHA-256 mismatch: " + file)
  }
  bytes
}

///|
async fn create_lot(
  root : String,
  ready : Bytes,
  plan : Bytes,
  rules : Bytes,
  earliest : Double,
) -> Int32 {
  let setup = lot_setup(ready, plan, rules, earliest)
  let dir = new_output_directory(root)
  defer dir.close()
  let lock = lock_workbench(root, create=true)
  defer lock.close()
  write_file_atomically(root + "/ready.json", ready)
  write_file_atomically(root + "/plan.json", plan)
  write_file_atomically(root + "/template.json", rules)
  write_file_atomically(root + "/origin.json", json_bytes(Json(earliest)))
  let state = inspect_lot(root, setup)
  line(state.summary.stringify())
  0
}

///|
async fn lot_retest(
  root : String,
  index : String,
  pin : String,
  ready : String,
  approved : String,
  target : String,
) -> Int32 {
  let old = retest_lot(root, index, pin)
  let plan = old.next_plan(old.tasks())
  let raw = pinned_lot_file(ready, approved, 8388608)
  old.validate_ready(parse_ready(raw))
  let last = old.inputs[old.inputs.length() - 1].series.sessions
  let first = old.inputs[0].series.policy
  create_lot(
    target,
    raw,
    json_bytes(plan),
    json_bytes(first.rules_for(first.board)),
    session_time(last[last.length() - 1]),
  )
}

///|
async fn read_lot(root : String) -> LotSetup {
  let raw = read_bytes(root + "/origin.json", 128)
  guard @json.parse(@utf8.decode(raw[:])[:]) is Number(t, repr=_) &&
    json_bytes(Json(t)) == raw else {
    raise UsageError("invalid lot time boundary")
  }
  lot_setup(
    read_bytes(root + "/ready.json", 8388608),
    read_bytes(root + "/plan.json", 65536),
    read_bytes(root + "/template.json", 65536),
    t,
  )
}

///|
struct LotState {
  diagnostic_inputs : Array[ScreenInput]
  failed_capture : Json
  sections : Array[Json]
  checkpoint : String
  summary : Json
  pins : Map[String, Json]
  verdict : Int32?
  cursor : String?
  stopped : Bool
  last_time : Double
}

///|
fn LotSetup::rules(self : LotSetup, i : Int32) -> Bytes raise {
  json_bytes(self.policy.rules_for(self.plan.boards[i]))
}

///|
fn LotSetup::check_series(
  self : LotSetup,
  series : SeriesRun,
  i : Int32,
  after : Double,
) -> Double raise {
  guard series.baseline.digest == self.baseline.digest &&
    series.rules_hash == sha256(self.rules(i)[:]) else {
    raise UsageError("lot readiness or rules changed in " + self.plan.slot(i))
  }
  let mut latest = after
  for j, session in series.sessions {
    let t = session_time(session)
    guard t >= latest && (j > 0 || t > latest) else {
      raise UsageError("lot sessions out of order")
    }
    latest = t
  }
  latest
}

///|
/// Successful positions are replayed using the regular screen verifier. Only the tail
/// may be unfinished or blocked. A stale checkpoint must never start a second slot.
async fn inspect_lot(
  root : String,
  setup : LotSetup,
  diagnose~ : Bool = false,
) -> LotState {
  let plan = setup.plan
  plan.check_slots(root)
  let pins = Map([])
  let mut partial = None
  let mut missing = false
  for slot in plan.slots {
    let path = root + "/" + slot
    if !@fs.exists(path[:]) {
      missing = true
      continue
    }
    guard !missing &&
      partial is None &&
      @fs.kind(path[:], follow_symlink=false) is Directory else {
      raise UsageError("lot slot gap or invalid directory before " + slot)
    }
    let report = path + "/report.json"
    if @fs.exists(report[:]) {
      let raw = read_bytes(report, 16777216)
      guard @json.parse(@utf8.decode(raw[:])[:], reject_duplicate_keys=true)
        is Object(f) else {
        raise UsageError("invalid lot report")
      }
      if f.get("status") == Some(Json(1)) {
        partial = Some(path)
      } else {
        pins[slot] = Json(sha256(raw[:]))
      }
    } else {
      partial = Some(path)
    }
  }
  let inputs = plan.replay(root, pins, partial=true)
  let n = inputs.length()
  let mut last_time = setup.earliest
  for i, input in inputs {
    last_time = setup.check_series(input.series, i, last_time)
  }
  let (status, summary) = plan.sections(
    inputs,
    "",
    StringBuilder(),
    StringBuilder(),
  )
  guard summary is Object(f) && f["sections"] is Array(sections) else {
    raise UsageError("invalid screening progress")
  }
  let mut reason = ""
  if n > 0 {
    let first = inputs[0]
    if first.status != 0 ||
      plan.limits
      .iter()
      .any(pair => {
        let xs = first.series.values[pair.0]
        pair.1.reference(xs[:], xs[:]).before_outside
      }) {
      guard n == 1 else {
        raise UsageError("lot continued after failed reference")
      }
      reason = "OPENING_REFERENCE"
    }
  }
  for i, section in sections {
    if section is Object(s) && s["status"] == Json(1) {
      guard n == plan.windows[i].closing + 1 else {
        raise UsageError("lot continued after held section")
      }
      reason = "REFERENCE_HOLD"
    }
  }
  let mut cursor = None
  let mut archived = None
  let mut active = Json::null()
  let mut failed_capture = Json::null()
  let mut blocked = false
  if partial is Some(path) {
    guard reason == "" else { raise UsageError("lot continued after stop") }
    let lock = lock_workbench(path, create=false)
    defer lock.close()
    let work = load_series(path)
    last_time = setup.check_series(work.series, n, last_time)
    let report = path + "/report.json"
    let finalized = @fs.exists(report[:])
    if finalized {
      guard work.series.blocked &&
        read_bytes(report, 16777216) == json_bytes(work.series.summary().1) else {
        raise UsageError("invalid blocked report")
      }
      reason = "ACQUISITION_FAILED"
      if diagnose && !work.series.records.is_empty() {
        failed_capture = work.series.records[work.series.records.length() - 1]
      }
    }
    blocked = work.series.blocked
    let count = work.digests.length()
    cursor = Some(work.checkpoint(count))
    archived = Some(count)
    active = work.progress(@fs.exists((path + "/PAUSE")[:]))
  }
  let stopped = reason != ""
  let progress = @scpi.lot_progress(
    plan.slots.length(),
    setup.policy.rounds,
    n,
    archived,
    stopped~,
    blocked~,
  )
  let verdict = if stopped {
    Some(1)
  } else if progress.action == "FINISH" {
    Some(status)
  } else {
    None
  }
  let key = Json::array([
    Json("moonscpi-lot-v1"),
    Json(setup.baseline.digest),
    Json(setup.plan_pin),
    Json(setup.template_pin),
    Json(setup.earliest),
    Json::object(pins),
    cursor.map(v => Json(v)).unwrap_or(Json::null()),
    Json(reason),
  ])
  let checkpoint = sha256(json_bytes(key)[:])
  let info = Json::object(
    Map([
      ("format", Json("moonscpi-lot-v1")),
      ("checkpoint", Json(checkpoint)),
      ("ready_sha256", Json(setup.baseline.digest)),
      ("plan_sha256", Json(setup.plan_pin)),
      ("template_sha256", Json(setup.template_pin)),
      ("action", Json(progress.action)),
      ("reason", Json(reason)),
      ("completed_slots", Json(n)),
      ("planned_slots", Json(plan.slots.length())),
      ("planned_rounds", Json(progress.planned_rounds)),
      ("archived_rounds", Json(progress.archived_rounds)),
      ("remaining_rounds", Json(progress.remaining_rounds)),
      (
        "next_round",
        progress.next_round.map(v => Json(v)).unwrap_or(Json::null()),
      ),
      ("closed_sections", Json(sections.length())),
      ("review_boards", f["review_boards"]),
      ("hold_boards", f["hold_boards"]),
      ("pending_samples", Json::array(plan.pending_slots(n))),
      ("screen_status", verdict.map(code => Json(code)).unwrap_or(Json::null())),
      ("active", active),
      (
        "next",
        if stopped || n == plan.slots.length() {
          Json::null()
        } else {
          plan.instruction(n)
        },
      ),
    ]),
  )
  {
    checkpoint,
    summary: info,
    diagnostic_inputs: if diagnose {
      inputs
    } else {
      []
    },
    failed_capture,
    pins,
    verdict,
    cursor,
    stopped,
    last_time,
    sections,
  }
}
