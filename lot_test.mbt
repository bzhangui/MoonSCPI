///|
test "short section shares its opening reference" {
  let order = @moonscpi.lot_order("REF", ["X", "Y", "X"], 2)
  assert_eq(order.map(x => x.slot), [
    "before", "sample-1", "sample-2", "check-2", "sample-3", "after",
  ])
  assert_eq(order.map(x => x.reference), [true, false, false, true, false, true])
  assert_eq(order.map(x => x.board), ["REF", "X", "Y", "REF", "X", "REF"])
}

///|
test "reject a different position even for the same board" {
  let order = @moonscpi.lot_order("REF", ["A", "A"], 1)
  order[1].confirm("sample-1", "A")
  for
    pair in [
      ("sample-2", "A"),
      ("sample-1", "a"),
      ("before", "REF"),
      ("sample-1", "A "),
    ] {
    let bad = Ok(order[1].confirm(pair.0, pair.1)) catch { e => Err(e) }
    assert_true(bad is Err(_))
  }
}

///|
test "lot board identifiers are bounded and references are distinct" {
  for id in ["", "REF", "../A", "-A", "A B", "A".repeat(65)] {
    let bad = Ok(@moonscpi.lot_order("REF", [id], 1)) catch { e => Err(e) }
    assert_true(bad is Err(_))
  }
}

///|
test "progress distinguishes interrupted and committed but unreported rounds" {
  let before = @moonscpi.lot_progress(6, 3, 1, None)
  assert_eq(before.action, "COLLECT")
  assert_eq(before.next_round, Some(1))
  let progress = @moonscpi.lot_progress(6, 3, 1, Some(2))
  assert_eq(progress.action, "RESUME")
  assert_eq(progress.next_round, Some(3))
  assert_eq(progress.remaining_rounds, 13)
  let last = @moonscpi.lot_progress(6, 3, 5, Some(3))
  assert_eq(last.action, "FINALIZE")
  assert_eq(last.next_round, None)
  assert_eq(@moonscpi.lot_progress(6, 3, 6, None).action, "FINISH")
}

///|
test "stop takes priority over completion and partial work" {
  let held = @moonscpi.lot_progress(3, 2, 3, None, stopped=true)
  assert_eq(held.action, "STOP")
  let blocked = @moonscpi.lot_progress(3, 2, 1, Some(1), stopped=true)
  assert_eq(blocked.action, "STOP")
  assert_eq(blocked.archived_rounds, 3)
  assert_eq(blocked.next_round, None)
}

///|
test "maximum lot counts and every checkpoint" {
  let slots = @moonscpi.lot_order("R", Array::make(32, "A")[:], 1).length()
  assert_eq(slots, 65)
  for i in 0..<slots {
    for j in 0..<129 {
      let p = @moonscpi.lot_progress(slots, 128, i, Some(j))
      assert_eq(p.planned_rounds, 8320)
      assert_eq(p.archived_rounds, i * 128 + j)
      assert_eq(p.archived_rounds + p.remaining_rounds, 8320)
    }
  }
}

///|
test "invalid slot counts and impossible progress fail closed" {
  for
    x in [
      (2, 2, 1, None),
      (66, 2, 1, None),
      (3, 1, 1, None),
      (3, 129, 1, None),
      (3, 2, -1, None),
      (3, 2, 4, None),
      (3, 2, 3, Some(0)),
      (3, 2, 1, Some(-1)),
      (3, 2, 0, Some(3)),
    ] {
    let bad = Ok(@moonscpi.lot_progress(x.0, x.1, x.2, x.3)) catch {
      e => Err(e)
    }
    assert_true(bad is Err(_))
  }
}

///|
test "an interrupted blocked series must only finalize without a new round" {
  let p = @moonscpi.lot_progress(3, 5, 1, Some(1), blocked=true)
  assert_eq(p.action, "FINALIZE")
  assert_eq(p.archived_rounds, 6)
  assert_eq(p.next_round, None)
  let bad = Ok(@moonscpi.lot_progress(3, 5, 1, Some(0), blocked=true)) catch {
    e => Err(e)
  }
  assert_true(bad is Err(_))
}
