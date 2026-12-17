///|
test "paused, restarted and zero-commit sessions" {
  assert_eq(@moonscpi.series_segments(5, 0, []), [])
  assert_eq(@moonscpi.series_segments(5, 2, [1, 3, 3]), [2, 0, 0])
  assert_eq(@moonscpi.series_segments(5, 5, [1, 3, 3, 5]), [2, 0, 2, 1])
  assert_eq(@moonscpi.series_segments(5, 3, [1, 3], blocked=true), [2, 1])
}

///|
test "invalid boundaries cannot conceal skipped or blocked rounds" {
  for starts in [[], [2], [1, 0], [1, 3, 2], [1, 5], Array::make(257, 1)] {
    let result = Ok(@moonscpi.series_segments(5, 3, starts[:])) catch {
      e => Err(e)
    }
    assert_true(result is Err(_))
  }
  let stopped = Ok(@moonscpi.series_segments(5, 3, [1, 4], blocked=true)) catch {
    e => Err(e)
  }
  assert_true(stopped is Err(_))
}

///|
test "maximum series length with a session for each measurement" {
  let starts = Array::makei(128, i => i + 1)
  assert_eq(@moonscpi.series_segments(128, 128, starts[:]), Array::make(128, 1))
}
