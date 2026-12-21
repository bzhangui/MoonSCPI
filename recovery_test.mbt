///|
test "recovery retains original sample order and distinct repeated labels" {
  let rows = @moonscpi.recovery_queue(["A", "B", "A", "A", "C"], [
    "PASS", "REVIEW", "HOLD", "HOLD", "UNTESTED",
  ])
  assert_eq(rows.map(r => r.sample), [1, 2, 3, 4, 5])
  assert_eq(rows.map(r => r.recovery_sample), [
    None,
    Some(1),
    Some(2),
    Some(3),
    Some(4),
  ])
  assert_eq(rows[0].resolve(None), "PASS")
  assert_eq(rows[1].resolve(Some("PASS")), "PASS")
  assert_eq(rows[2].resolve(Some("REVIEW")), "REVIEW")
}

///|
test "an unfinished interval and the failed position are collected again" {
  let rows = @moonscpi.recovery_queue(["A", "B", "C", "D"], [
    "PASS", "PENDING", "FAILED", "UNTESTED",
  ])
  assert_eq(rows.map(r => r.recovery_sample), [None, Some(1), Some(2), Some(3)])
}

///|
test "unusable replacement readings cannot clear earlier failures" {
  let row = @moonscpi.recovery_queue(["A"], ["FAILED"])[0]
  for condition in ["PENDING", "FAILED", "UNTESTED", "HOLD"] {
    assert_eq(row.resolve(Some(condition)), "HOLD")
  }
}

///|
test "a missing or surplus replacement cannot be merged" {
  let rows = @moonscpi.recovery_queue(["A", "A"], ["PASS", "REVIEW"])
  for pair in [(0, Some("PASS")), (1, None), (1, Some("SKIP"))] {
    let result = Ok(rows[pair.0].resolve(pair.1)) catch { e => Err(e) }
    assert_true(result is Err(_))
  }
}

///|
test "reject reordered stop records and invented states" {
  for
    pair in [
      ("FAILED", "PASS"),
      ("FAILED", "FAILED"),
      ("PENDING", "REVIEW"),
      ("HOLD", "PENDING"),
      ("HOLD", "FAILED"),
      ("UNTESTED", "HOLD"),
      ("PASS", "SKIP"),
    ] {
    let result = Ok(@moonscpi.recovery_queue(["A", "B"], [pair.0, pair.1])) catch {
      e => Err(e)
    }
    assert_true(result is Err(_))
  }
}

///|
test "empty, unpaired or invalid identifiers fail closed" {
  for
    pair in [
      ([], []),
      (["A"], []),
      (["A/B"], ["PASS"]),
      (Array::make(33, "A"), Array::make(33, "HOLD")),
    ] {
    let result = Ok(@moonscpi.recovery_queue(pair.0[:], pair.1[:])) catch {
      e => Err(e)
    }
    assert_true(result is Err(_))
  }
}

///|
test "all possible stop boundaries preserve each remaining sample" {
  for n in 1..<33 {
    for i in 0..<n {
      let findings = Array::make(n, "UNTESTED")
      for j in 0..<i {
        findings[j] = "PASS"
      }
      findings[i] = "FAILED"
      let rows = @moonscpi.recovery_queue(Array::make(n, "A")[:], findings[:])
      assert_eq(rows[n - 1].recovery_sample, Some(n - i))
    }
  }
}
