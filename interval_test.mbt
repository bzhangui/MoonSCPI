///|
test "all supported cadences cover each sample exactly once and share checks" {
  for n in 1..<33 {
    for every in 1..<(n + 1) {
      let windows = @moonscpi.screen_windows(n, every)
      assert_eq(windows.length(), (n + every - 1) / every)
      let mut next = 1
      let mut start = 0
      for w in windows {
        assert_eq(w.opening, start)
        assert_eq(w.first_sample, next)
        assert_eq(w.closing - w.opening - 1, w.last_sample - w.first_sample + 1)
        assert_true(
          w.last_sample <= n &&
          w.last_sample >= next &&
          w.last_sample - next < every,
        )
        start = w.closing
        next = w.last_sample + 1
      }
      assert_eq(next, n + 1)
      assert_eq(start, n + windows.length())
    }
  }
}

///|
test "reject gaps and excessive cadence before scheduling" {
  for pair in [(0, 1), (1, 0), (2, 3), (2, -1), (33, 1)] {
    let result = Ok(@moonscpi.screen_windows(pair.0, pair.1)) catch {
      e => Err(e)
    }
    assert_true(result is Err(_))
  }
}

///|
test "interior excursion is visible even with identical lot endpoints" {
  let rule = limits()
  let a = [20.0, 20.0]
  let b = [22.0, 22.0]
  assert_true(rule.interval(a[:], a[:], b[:]).hold)
  assert_true(rule.interval(a[:], b[:], a[:]).hold)
  assert_false(rule.interval(a[:], a[:], a[:]).hold)
}

///|
test "bounded adjacent steps still trigger cumulative drift" {
  let r = limits().interval([20.0, 20.0], [21.0, 21.0], [22.0, 22.0])
  assert_false(r.pair.shifted)
  assert_true(r.anchor_failed && r.hold)
  assert_eq(r.opening_delta_mv, 1.0)
  assert_eq(r.closing_delta_mv, 2.0)
}

///|
test "negative pair drift between opposite edges and inclusive anchor limit" {
  let r = limits().interval([20.0, 20.0], [21.0, 21.0], [19.0, 19.0])
  assert_true(r.pair.shifted && r.hold && !r.anchor_failed)
  let stable = limits().interval([20.0, 20.0], [20.0, 20.0], [19.0, 19.0])
  assert_false(stable.hold)
  assert_eq(stable.pair.center_mv, 19.5)
}

///|
test "unqualified initial reference poisons even two later good checks" {
  let r = limits().interval([23.0, 23.0], [20.0, 20.0], [20.0, 20.0])
  assert_true(r.hold && r.anchor_failed)
  let result = Ok(limits().interval([20.0], [20.0, 20.0], [20.0, 20.0])) catch {
    e => Err(e)
  }
  assert_true(result is Err(_))
}
