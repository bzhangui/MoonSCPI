///|
test "ninety percent and the exact limit warn without changing a pass" {
  let r = limits().reference([20.0, 20.0], [20.0, 20.0])
  for value in [18.0, 18.2, 21.8, 22.0, 22.0000000005] {
    let m = r.margins([value, value])
    assert_eq(m.map(x => x.level), ["WATCH", "OK", "OK"])
    assert_eq(r.compare([value, value]).failed, [])
    assert_true(m[0].remaining_mv >= 0.0)
  }
  assert_eq(r.margins([21.79, 21.79])[0].level, "OK")
}

///|
test "keep peak direction and the first equal absolute excursion" {
  let r = limits().reference([20.0, 20.0, 20.0], [20.0, 20.0, 20.0])
  let m = r.margins([20.0, 16.0, 24.0])
  assert_eq(m.map(x => x.level), ["OK", "OVER", "OVER"])
  assert_eq(m[1].peak_round, Some(2))
  assert_eq(m[1].delta_mv, -4.0)
  assert_eq(m[1].remaining_mv, -1.0)
  assert_eq(m[0].peak_round, None)
}

///|
test "less noise does not use noise headroom" {
  let r = limits().reference([18.0, 22.0], [20.0, 20.0])
  let m = r.margins([20.0, 20.0])
  assert_true(m[2].delta_mv < -2.0)
  assert_eq(m[2].level, "OK")
  assert_eq(m[2].remaining_mv, 1.0)
}

///|
test "zero tolerance does not divide by zero or warn at zero" {
  let cfg = @moonscpi.ScreenLimits::parse(
    @json.parse(
      (
        #|{"target_mv":0,"max_bias_mv":0,"max_shift_mv":0,"max_mean_delta_mv":0,"max_peak_delta_mv":0,"max_noise_increase_mv":0}
      ),
    ),
  )
  let r = cfg.reference([0.0, 0.0], [0.0, 0.0])
  assert_eq(r.margins([0.0, 0.0]).map(x => x.level), ["OK", "OK", "OK"])
  assert_eq(r.margins([0.01, 0.01]).map(x => x.level), ["OVER", "OVER", "OK"])
}

///|
test "invalid intervals and incomplete readings have no margins" {
  let r = limits().reference([19.0, 19.0], [21.0, 21.0])
  let bad = Ok(r.margins([20.0, 20.0])) catch { e => Err(e) }
  assert_true(bad is Err(_))
  let valid = limits().reference([20.0, 20.0], [20.0, 20.0])
  let short = Ok(valid.margins([19.0])) catch { e => Err(e) }
  assert_true(short is Err(_))
}

///|
test "over-limit labels agree with screening for signed sweeps" {
  let r = limits().reference([20.0, 20.0], [20.0, 20.0])
  for i in 0..<21 {
    for j in 0..<21 {
      let x = [15.0 + i.to_double() / 2.0, 15.0 + j.to_double() / 2.0]
      let m = r.margins(x[:])
      assert_eq(
        m.filter(t => t.level == "OVER").map(t => t.rule),
        r.compare(x[:]).failed,
      )
      assert_eq(m[1].limit_mv, 3.0)
    }
  }
}
