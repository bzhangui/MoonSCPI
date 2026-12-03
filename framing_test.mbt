///|
test "ASCII LF and CRLF across every fragment boundary" {
  let wire = b"5.001E+0\r\n"
  for cut in 0..<wire.length() {
    let parser = @moonscpi.Decoder::new(Text)
    assert_true(parser.feed(wire[:cut]) is None)
    assert_true(parser.feed(wire[cut:]) is Some(Line("5.001E+0")))
    assert_eq(parser.wire(), wire)
  }
  assert_true(@moonscpi.decode(Text, b"ok\n"[:]) is Line("ok"))
}

///|
test "binary blocks counted by bytes even with newline and hash in the body" {
  let wire = b"#14\n#\x00\xff\r\n"
  for cut in 0..<wire.length() {
    let parser = @moonscpi.Decoder::new(Block(CRLF))
    assert_true(parser.feed(wire[:cut]) is None)
    guard parser.feed(wire[cut:]) is Some(Binary(bytes)) else {
      fail("expected binary")
    }
    assert_eq(bytes, b"\n#\x00\xff")
  }
  assert_true(@moonscpi.decode(Block(NoTerminator), b"#10"[:]) is Binary(b""))
}

///|
test "definite block rejects bad header, suffix, truncated and excessive content" {
  for
    wire in [b"#0x\n", b"#1x\n", b"#14a\n", b"#11a\r", b"#11a\nx", b"#71048577"] {
    let result = Ok(@moonscpi.decode(Block(LF), wire[:])) catch { e => Err(e) }
    assert_true(result is Err(@moonscpi.FrameError(_)))
  }
}

///|
test "ASCII rejects extra lines, control bytes and oversize before large allocations" {
  for wire in [b"ok\nx", b"ok\rx\n", b"\xff\n", b"truncated"] {
    let result = Ok(@moonscpi.decode(Text, wire[:])) catch { e => Err(e) }
    assert_true(result is Err(@moonscpi.FrameError(_)))
  }
  let parser = @moonscpi.Decoder::new(Text)
  let huge = Bytes::make(@moonscpi.MAX_TEXT_BYTES + 3, b'a')
  let result = Ok(parser.feed(huge[:])) catch { e => Err(e) }
  assert_true(result is Err(@moonscpi.FrameError(_)))
  assert_eq(parser.received(), 0)
}
