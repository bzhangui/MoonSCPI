///|
fn limits() -> @moonscpi.ScreenLimits raise @moonscpi.ScpiError {
  @moonscpi.ScreenLimits::parse(
    @json.parse(
      (
        #|{"target_mv":20,"max_bias_mv":2,"max_shift_mv":1,"max_mean_delta_mv":2,"max_peak_delta_mv":3,"max_noise_increase_mv":1}
      ),
    ) catch {
      _ => abort("fixture")
    },
  )
}

///|
test "reference centers both checks and accepts exact bounds" {
  let r = limits().reference([21.0, 21.0, 21.0], [22.0, 22.0, 22.0])
  assert_eq(r.center_mv, 21.5)
  let x = r.compare([22.5, 23.5, 24.5])
  assert_eq(x.peak_round, 3)
  assert_eq(x.failed, [])
}

///|
test "constant common bias blocks even without drift" {
  let r = limits().reference([23.0, 23.0], [23.0, 23.0])
  assert_true(r.before_outside && r.after_outside && !r.shifted)
  let result = Ok(r.compare([20.0, 20.0])) catch { e => Err(e) }
  assert_true(result is Err(_))
}

///|
test "negative shift inside absolute band blocks comparison" {
  let r = limits().reference([21.0, 21.0], [19.0, 19.0])
  assert_true(r.shifted && !r.after_outside && !r.before_outside)
  assert_eq(r.shift_mv, -2.0)
}

///|
test "opposite deviations cancel in the mean but not peak or noise" {
  let r = limits().reference([20.0, 20.0, 20.0], [20.0, 20.0, 20.0])
  let x = r.compare([20.0, 16.0, 24.0])
  assert_eq(x.failed, ["peak", "noise"])
  assert_eq(x.peak_delta_mv, -4.0)
  assert_eq(x.peak_round, 2)
}

///|
test "noise considers larger reference deviation and rejects truncated sample" {
  let r = limits().reference([19.0, 20.0, 21.0], [20.0, 20.0, 20.0])
  let x = r.compare([18.0, 20.0, 22.0])
  assert_eq(x.failed, [])
  assert_eq(x.noise_increase_mv, 1.0)
  let result = Ok(r.compare([21.0, 21.0])) catch { e => Err(e) }
  assert_true(result is Err(_))
}

///|
test "reference requires equal sizes and finite differences" {
  for xs in [[20.0], [20.0, 20.0, 20.0], [1.0e308, 1.0e308]] {
    let result = Ok(limits().reference([-1.0e308, -1.0e308], xs[:])) catch {
      e => Err(e)
    }
    assert_true(result is Err(_))
  }
}

///|
test "screen preflight rejects signed underflow in every numeric field" {
  for
    key in [
      "target_mv", "max_bias_mv", "max_shift_mv", "max_mean_delta_mv", "max_peak_delta_mv",
      "max_noise_increase_mv",
    ] {
    for raw in ["1e-450", "-1e-450"] {
      let data =
        #|{"target_mv":20,"max_bias_mv":2,"max_shift_mv":1,"max_mean_delta_mv":2,"max_peak_delta_mv":3,"max_noise_increase_mv":1}
      guard @json.parse(data) is Object(fields) else { fail("invalid fixture") }
      fields[key] = @json.parse(raw[:], preserve_number_repr=true)
      let result = Ok(@moonscpi.ScreenLimits::parse(Json::object(fields))) catch {
        e => Err(e)
      }
      assert_true(result is Err(_))
    }
  }
}
