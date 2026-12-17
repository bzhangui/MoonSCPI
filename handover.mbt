///|
/// Count committed rounds per acquisition session. Zero means a writer
/// stopped before committing its first archive. Round numbers start at one.
pub fn series_segments(
  planned : Int32,
  archived : Int32,
  starts : ArrayView[Int32],
  blocked~ : Bool = false,
) -> Array[Int32] raise ScpiError {
  guard planned >= 2 &&
    planned <= 128 &&
    archived >= 0 &&
    archived <= planned &&
    starts.length() <= 256 &&
    (!blocked || archived > 0) &&
    (starts.length() > 0 || archived == 0) else {
    raise TraceError("invalid series progress")
  }
  let counts = []
  let mut first = 1
  for i, n in starts {
    guard n >= first &&
      n <= planned &&
      n <= archived + 1 &&
      (!blocked || n <= archived) &&
      (i > 0 || n == 1) else {
      raise TraceError("invalid series session boundary")
    }
    if i > 0 {
      counts.push(n - first)
    }
    first = n
  }
  if starts.length() > 0 {
    counts.push(archived + 1 - first)
  }
  counts
}
