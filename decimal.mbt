///|
// Align the shortest round-trip decimal representations only at the
// floating-point boundary. No fixed epsilon is added to an instrument limit.
fn decimal_parts(value : Double) -> (@bigint.BigInt, Int32) {
  let mut n = @bigint.BigInt::from_int(0)
  let ten = @bigint.BigInt::from_int(10)
  let mut scale = 0
  let mut fraction = false
  let mut exponent = false
  let mut sign = 1
  let mut power = 0
  for c in value.abs().to_string() {
    match c {
      '.' => fraction = true
      'e' | 'E' => exponent = true
      '+' => ()
      '-' => sign = -1
      _ if exponent => power = power * 10 + (c.to_int() - 48)
      _ => {
        n = n * ten + @bigint.BigInt::from_int(c.to_int() - 48)
        if fraction {
          scale += 1
        }
      }
    }
  }
  (if value < 0.0 { -n } else { n }, sign * power - scale)
}

///|
fn decimal_align(
  n : @bigint.BigInt,
  e : Int32,
  common : Int32,
) -> @bigint.BigInt {
  if e == common || n.compare_int(0) == 0 {
    n
  } else {
    n * @bigint.BigInt::from_int(10).pow(@bigint.BigInt::from_int(e - common))
  }
}
