///|
test "a barcode can be retired once and still recur in a later queue" {
  let first = @moonscpi.recovery_queue(["A", "B", "A", "A"], [
    "PASS", "REVIEW", "HOLD", "UNTESTED",
  ])
  let second = @moonscpi.recovery_queue(["B", "A", "A"], [
    "PASS", "PENDING", "FAILED",
  ])
  let third = @moonscpi.recovery_queue(["A", "A"], ["PASS", "HOLD"])
  let history = @moonscpi.recovery_history([first, second, third])
  assert_eq(history.map(r => r.next_sample), [None, None, None, Some(1)])
  assert_eq(history[3].slots, [4, 3, 2])
  assert_eq(history[3].observations, ["UNTESTED", "FAILED", "HOLD"])
  assert_eq(history[0].observations, ["PASS"])
  let complete = @moonscpi.recovery_history([
    first,
    second,
    third,
    @moonscpi.recovery_queue(["A"], ["REVIEW"]),
  ])
  assert_eq(complete.map(r => r.decision), ["PASS", "PASS", "PASS", "REVIEW"])
  assert_eq(complete[3].next_sample, None)
}

///|
test "a stopped retry never reuses earlier readings to clear a review" {
  let first = @moonscpi.recovery_queue(["A", "B"], ["REVIEW", "HOLD"])
  let second = @moonscpi.recovery_queue(["A", "B"], ["FAILED", "UNTESTED"])
  let h = @moonscpi.recovery_history([first, second])
  assert_eq(h.map(r => r.decision), ["HOLD", "HOLD"])
  assert_eq(h.map(r => r.next_sample), [Some(1), Some(2)])
}

///|
test "cannot append after a complete review, drop or reorder positions" {
  let stop = @moonscpi.recovery_queue(["A", "B"], ["FAILED", "UNTESTED"])
  let finish = @moonscpi.recovery_queue(["A", "B"], ["REVIEW", "PASS"])
  let missing = @moonscpi.recovery_queue(["A"], ["PASS"])
  let swapped = @moonscpi.recovery_queue(["B", "A"], ["PASS", "PASS"])
  for
    lots in [
      [stop, missing],
      [stop, swapped],
      [stop, [finish[1], finish[0]]],
      [finish, missing],
      [],
      [[]],
    ] {
    let res = Ok(@moonscpi.recovery_history(lots[:])) catch { e => Err(e) }
    assert_true(res is Err(_))
  }
}

///|
test "bounded history at full width" {
  let queue = @moonscpi.recovery_queue(
    Array::make(32, "A")[:],
    Array::make(32, "UNTESTED")[:],
  )
  let lots = Array::make(9, queue)
  let h = @moonscpi.recovery_history(lots[:])
  assert_eq(h[31].slots, Array::make(9, 32))
  let too_many = Ok(@moonscpi.recovery_history(Array::make(10, queue)[:])) catch {
    e => Err(e)
  }
  assert_true(too_many is Err(_))
}

///|
test "all pairs of shrinking prefixes retain original sample numbers" {
  for n in 1..<33 {
    let boards = Array::make(n, "DUT")
    for kept in 0..<n {
      let first = @moonscpi.recovery_queue(
        boards[:],
        Array::makei(n, i => if i < kept { "PASS" } else { "HOLD" })[:],
      )
      let second = @moonscpi.recovery_queue(
        boards[kept:],
        Array::make(n - kept, "PASS")[:],
      )
      let result = @moonscpi.recovery_history([first, second])
      assert_eq(result[n - 1].slots, [n, n - kept])
      assert_true(
        result.iter().all(r => r.decision == "PASS" && r.next_sample == None),
      )
    }
  }
}
