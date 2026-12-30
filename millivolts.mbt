///|
// A decimal numerator times 10^exponent divided by a positive sample count.
// Keep the divisor until after both the limit and the change gate are tested.
priv struct Millivolts {
  n : @bigint.BigInt
  exponent : Int32
  count : @bigint.BigInt
}

///|
fn mv_unit(unit : String) -> Int32 {
  if unit == "V" {
    3
  } else {
    0
  }
}

///|
fn mean_mv(rows : Array[Reading]) -> Millivolts {
  let mut sum = @bigint.BigInt::from_int(0)
  let mut exponent = 0
  for row in rows {
    let (n, e) = decimal_parts(row.value)
    let common = exponent.min(e)
    sum = decimal_align(sum, exponent, common) + decimal_align(n, e, common)
    exponent = common
  }
  {
    n: sum,
    exponent: exponent + mv_unit(rows[0].unit),
    count: @bigint.BigInt::from_int(rows.length()),
  }
}

///|
fn Millivolts::distance(self : Millivolts, other : Millivolts) -> Millivolts {
  let exponent = self.exponent.min(other.exponent)
  let left = decimal_align(self.n, self.exponent, exponent) * other.count
  let right = decimal_align(other.n, other.exponent, exponent) * self.count
  { n: (left - right).abs(), exponent, count: self.count * other.count, }
}

///|
fn Millivolts::exceeds(self : Millivolts, limit : Double) -> Bool {
  let (n, e) = decimal_parts(limit)
  let common = self.exponent.min(e)
  decimal_align(self.n, self.exponent, common) >
  decimal_align(n, e, common) * self.count
}

///|
fn Millivolts::display(self : Millivolts) -> Double? {
  // Only the JSON/display projection rounds. Supply at least 24 significant
  // digits even for a numerator of one and two different sample counts.
  let shift = self.count.to_string().length() + 24
  let digits = decimal_align(self.n, shift, 0) / self.count
  let text = digits.to_string() + "e" + (self.exponent - shift).to_string()
  let value = @string.parse_double(text[:]) catch { _ => return None }
  if value.is_finite() {
    Some(value)
  } else {
    None
  }
}
