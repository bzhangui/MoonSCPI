///|
test "same board keeps its position and reviews precede warnings" {
  let tasks = @moonscpi.confirmation_queue(
    ["A", "B", "A", "B", "A"],
    ["WATCH", "PASS", "REVIEW", "REVIEW", "WATCH"],
    include_watch=true,
  )
  assert_eq(tasks.map(t => t.original_sample), [3, 4, 1, 5])
  assert_eq(tasks.map(t => t.sample), [1, 2, 3, 4])
  assert_eq(tasks.map(t => t.board), ["A", "B", "A", "A"])
  assert_eq(tasks.map(t => t.trigger), ["REVIEW", "REVIEW", "WATCH", "WATCH"])
}

///|
test "no implicit watch work or stable boards" {
  assert_true(
    @moonscpi.confirmation_queue(["A", "B"], ["WATCH", "PASS"]).is_empty(),
  )
  assert_true(
    @moonscpi.confirmation_queue(["A"], ["PASS"], include_watch=true).is_empty(),
  )
  let t = @moonscpi.confirmation_queue(["A", "A"], ["WATCH", "REVIEW"])
  assert_eq(t.length(), 1)
  assert_eq(t[0].original_sample, 2)
}

///|
test "a later good reading cannot rewrite a prior alert" {
  let t = @moonscpi.confirmation_queue(
    ["A", "A"],
    ["WATCH", "REVIEW"],
    include_watch=true,
  )
  assert_eq(t[0].outcome("PASS"), "PASS_AFTER_REVIEW")
  assert_eq(t[0].outcome("WATCH"), "WATCH_AFTER_REVIEW")
  assert_eq(t[0].outcome("REVIEW"), "REVIEW_AGAIN")
  assert_eq(t[1].outcome("PASS"), "WATCH_CLEARED")
  assert_eq(t[1].outcome("WATCH"), "WATCH_AGAIN")
  assert_eq(t[1].outcome("REVIEW"), "NEW_REVIEW")
  for x in t {
    for missing in ["HOLD", "FAILED", "UNTESTED", "PENDING"] {
      assert_eq(x.outcome(missing), "UNRESOLVED")
    }
    let unknown = Ok(x.outcome("OK")) catch { e => Err(e) }
    assert_true(unknown is Err(_))
  }
}

///|
test "reject incomplete or invalid original slots" {
  for reason in ["HOLD", "FAILED", "PENDING", "UNTESTED", ""] {
    let result = Ok(
      @moonscpi.confirmation_queue(["A", "B"], ["REVIEW", reason]),
    ) catch {
      e => Err(e)
    }
    assert_true(result is Err(_))
  }
  for name in ["", "/", "evil,board"] {
    let result = Ok(@moonscpi.confirmation_queue([name], ["PASS"])) catch {
      e => Err(e)
    }
    assert_true(result is Err(_))
  }
  let mismatch = Ok(@moonscpi.confirmation_queue(["A"], [])) catch {
    e => Err(e)
  }
  assert_true(mismatch is Err(_))
}

///|
test "maximum supported repeated positions keep distinct tasks" {
  for n in 0..<34 {
    let result = Ok(
      @moonscpi.confirmation_queue(
        Array::make(n, "DUT")[:],
        Array::make(n, "REVIEW")[:],
      ),
    ) catch {
      e => Err(e)
    }
    if n == 0 || n == 33 {
      assert_true(result is Err(_))
    } else {
      guard result is Ok(tasks) else { fail("valid size") }
      assert_eq(tasks.length(), n)
      assert_eq(tasks[n - 1].original_sample, n)
    }
  }
}
