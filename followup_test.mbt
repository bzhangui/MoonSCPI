///|
test "deduplicate in order of first unresolved slot and retain both causes" {
  let tasks = @moonscpi.retest_queue(["A", "B", "A", "B", "A"], [
    "PASS", "HOLD", "REVIEW", "REVIEW", "PASS",
  ])
  assert_eq(tasks.map(t => t.board), ["B", "A"])
  assert_eq(tasks[0].held_slots, [2])
  assert_eq(tasks[0].review_slots, [4])
  assert_eq(tasks[1].review_slots, [3])
  assert_eq(tasks[0].outcome("PASS"), "PASS_AFTER_REVIEW")
}

///|
test "no extra samples when all passed" {
  assert_true(@moonscpi.retest_queue(["A", "B"], ["PASS", "PASS"]).is_empty())
}

///|
test "held samples are not failed observations" {
  let t = @moonscpi.retest_queue(["A"], ["HOLD"])[0]
  assert_eq(t.outcome("PASS"), "PASS_AFTER_HOLD")
  assert_eq(t.outcome("REVIEW"), "NEW_REVIEW")
  assert_eq(t.outcome("HOLD"), "BENCH_HOLD")
}

///|
test "repeat review and reference failure are distinct" {
  let t = @moonscpi.retest_queue(["B"], ["REVIEW"])[0]
  assert_eq(t.outcome("REVIEW"), "REVIEW_AGAIN")
  assert_eq(t.outcome("HOLD"), "BENCH_HOLD")
  let bad = Ok(t.outcome("OK")) catch { e => Err(e) }
  assert_true(bad is Err(_))
}

///|
test "reject missing, invalid and oversized input" {
  for
    pair in [
      (["B"], []),
      ([], []),
      (["A"], ["SKIP"]),
      (["../A"], ["PASS"]),
      (Array::make(33, "A"), Array::make(33, "HOLD")),
    ] {
    let bad = Ok(@moonscpi.retest_queue(pair.0[:], pair.1[:])) catch {
      e => Err(e)
    }
    assert_true(bad is Err(_))
  }
}

///|
test "all 32 occurrences are retained for one board" {
  let t = @moonscpi.retest_queue(
    Array::make(32, "A")[:],
    Array::make(32, "REVIEW")[:],
  )
  assert_eq(t.length(), 1)
  assert_eq(t[0].review_slots[31], 32)
}
