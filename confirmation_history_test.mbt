///|
test "a review and a watch both retire before a stop" {
  let tasks = @moonscpi.confirmation_queue(
    ["A", "B", "A", "A"],
    ["WATCH", "REVIEW", "WATCH", "REVIEW"],
    include_watch=true,
  )
  let h = @moonscpi.confirmation_history(tasks[:], [
    ["REVIEW", "WATCH", "HOLD", "UNTESTED"],
    ["PASS", "FAILED"],
  ])
  assert_eq(h.map(r => r.task.original_sample), [2, 4, 1, 3])
  assert_eq(h.map(r => r.outcome), [
    "REVIEW_AGAIN", "WATCH_AFTER_REVIEW", "WATCH_CLEARED", "UNRESOLVED",
  ])
  assert_eq(h.map(r => r.next_sample), [None, None, None, Some(1)])
  assert_eq(h[3].slots, [4, 2])
  assert_eq(h[3].observations, ["UNTESTED", "FAILED"])
}

///|
test "complete after several unqualified attempts" {
  let t = @moonscpi.confirmation_queue(["A", "B"], ["REVIEW", "REVIEW"])
  let h = @moonscpi.confirmation_history(t[:], [
    ["UNTESTED", "UNTESTED"],
    ["PASS", "PENDING"],
    ["HOLD"],
    ["REVIEW"],
  ])
  assert_eq(h[1].slots, [2, 2, 1, 1])
  assert_eq(h[1].outcome, "REVIEW_AGAIN")
  assert_eq(h[1].next_sample, None)
}

///|
test "no retry after a completed review and no partial suffix" {
  let t = @moonscpi.confirmation_queue(["A", "B"], ["REVIEW", "REVIEW"])
  for
    a in [
      [["PASS", "REVIEW"], ["PASS"]],
      [["HOLD", "PASS"]],
      [["FAILED", "WATCH"]],
      [["PASS", "BAD"]],
      [["HOLD", "UNTESTED"], ["PASS"]],
      [["PASS", "PENDING"], ["PASS", "PASS"]],
      [["PENDING", "FAILED"]],
      [["PASS"]],
      [],
    ] {
    let r = Ok(@moonscpi.confirmation_history(t[:], a[:])) catch { e => Err(e) }
    assert_true(r is Err(_))
  }
}

///|
test "confirmation attempt limit includes eight resumptions" {
  let t = @moonscpi.confirmation_queue(["A"], ["REVIEW"])
  let a = Array::make(9, ["FAILED"])
  let h = @moonscpi.confirmation_history(t[:], a[:])
  assert_eq(h[0].slots.length(), 9)
  a.push(["PASS"])
  let r = Ok(@moonscpi.confirmation_history(t[:], a[:])) catch { e => Err(e) }
  assert_true(r is Err(_))
}

///|
test "reject duplicated and reordered original tasks" {
  let t = @moonscpi.confirmation_queue(
    ["A", "B"],
    ["WATCH", "REVIEW"],
    include_watch=true,
  )
  let other = @moonscpi.confirmation_queue(
    ["A", "B"],
    ["REVIEW", "WATCH"],
    include_watch=true,
  )
  for a in [[t[1], t[0]], [t[0], other[1]], [other[0], t[1]]] {
    let r = Ok(@moonscpi.confirmation_history(a[:], [["PASS", "PASS"]])) catch {
      e => Err(e)
    }
    assert_true(r is Err(_))
  }
}

///|
test "all stop positions preserve every earlier decision" {
  let tasks = @moonscpi.confirmation_queue(
    Array::make(32, "X")[:],
    Array::make(32, "REVIEW")[:],
  )
  for stop in 0..<32 {
    let batch = Array::makei(32, i => {
      if i < stop {
        "REVIEW"
      } else if i == stop {
        "FAILED"
      } else {
        "UNTESTED"
      }
    })
    let h = @moonscpi.confirmation_history(tasks[:], [
      batch,
      Array::make(32 - stop, "PASS"),
    ])
    for i, r in h {
      assert_eq(
        r.outcome,
        if i < stop {
          "REVIEW_AGAIN"
        } else {
          "PASS_AFTER_REVIEW"
        },
      )
      assert_eq(r.slots, if i < stop { [i + 1] } else { [i + 1, i - stop + 1] })
    }
  }
}
