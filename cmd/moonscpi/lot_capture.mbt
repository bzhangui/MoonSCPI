///|
fn LotState::expect(self : LotState, pin : String) -> Unit raise UsageError {
  guard self.checkpoint == pin else { raise UsageError("stale lot checkpoint") }
}

///|
async fn lot_status(root : String, pin : String?) -> Int32 {
  let lock = lock_workbench(root, create=false)
  defer lock.close()
  let state = inspect_lot(root, read_lot(root))
  if pin is Some(p) {
    state.expect(p)
  }
  line(state.summary.stringify())
  if state.stopped {
    1
  } else {
    0
  }
}

///|
/// A single invocation can only advance the confirmed board. Publish the initialized
/// directory atomically before opening any connection, even for the first round.
async fn lot_step(
  root : String,
  pin : String,
  slot : String,
  board : String,
  count : Int32,
  timeout : Int32,
) -> Int32 {
  let lock = lock_workbench(root, create=false)
  defer lock.close()
  let setup = read_lot(root)
  let state = inspect_lot(root, setup)
  state.expect(pin)
  let i = state.pins.length()
  guard !state.stopped && i < setup.plan.slots.length() else {
    raise UsageError("lot is stopped or complete")
  }
  let expected = setup.plan.order[i]
  expected.confirm(slot, board)
  let path = root + "/" + expected.slot
  if state.cursor is None {
    let temp = root + "/.init-" + slot + "-" + @env.now().to_string()
    {
      let dir = new_output_directory(temp)
      defer dir.close()
      let stage_lock = lock_workbench(temp, create=true)
      defer stage_lock.close()
      write_file_atomically(temp + "/ready.json", setup.ready)
      write_file_atomically(temp + "/rules.json", setup.rules(i))
    }
    @fs.rename(temp[:], path[:], replace=false)
  }
  let code = {
    let current = lock_workbench(path, create=false)
    defer current.close()
    let work = load_series(path)
    guard work.series.baseline.digest == setup.baseline.digest &&
      work.series.rules_hash == sha256(setup.rules(i)[:]) else {
      raise UsageError("lot settings changed")
    }
    let matches = match state.cursor {
      Some(token) => token == work.checkpoint(work.digests.length())
      None => work.series.sessions.is_empty() && work.digests.is_empty()
    }
    guard matches else {
      raise UsageError("series changed during confirmation")
    }
    guard work.terminal() || @env.now().to_double() > state.last_time else {
      raise UsageError("lot clock did not advance")
    }
    work.advance(count, timeout, quiet=true)
  }
  let updated = inspect_lot(root, setup)
  line(updated.summary.stringify())
  updated.verdict.unwrap_or(if code == 3 { 3 } else { 0 })
}

///|
/// Use the exact v2 index and reporting engine so existing review tools and retests
/// work on completed lots. A final reference HOLD can still be exported.
async fn lot_finish(
  root : String,
  pin : String,
  target : String,
  verify : Bool,
) -> Int32 {
  let lock = lock_workbench(root, create=false)
  defer lock.close()
  let setup = read_lot(root)
  let state = inspect_lot(root, setup)
  state.expect(pin)
  guard state.pins.length() == setup.plan.slots.length() else {
    raise UsageError("incomplete lot cannot be exported")
  }
  let raw = json_bytes(
    Json::object(
      Map([
        ("format", Json(setup.plan.index_format())),
        ("plan", setup.raw),
        ("reports", Json::object(state.pins)),
      ]),
    ),
  )
  let index = target + "/index.json"
  if verify {
    guard read_bytes(index, 131072) == raw else {
      raise UsageError("recomputed lot index mismatch")
    }
  } else {
    let dir = new_output_directory(target)
    defer dir.close()
    write_file_atomically(index, raw)
  }
  screen_run(root, index, sha256(raw[:]), target + "/result", verify)
}
