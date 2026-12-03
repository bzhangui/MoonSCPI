///|
test "batch keeps declared ordering and accepts repeated endpoints" {
  let text =
    #|{"name":"lot","boards":[{"id":"b-2","host":"127.0.0.1","port":5025},{"id":"A_1","host":"127.0.0.1","port":5025}]}
  let batch = @moonscpi.Batch::parse(text)
  assert_eq(batch.name, "lot")
  assert_eq(batch.boards.map(board => board.id), ["b-2", "A_1"])
  assert_eq(batch.boards.map(board => board.port), [5025, 5025])
}

///|
test "batch rejects duplicate IDs even when casing differs" {
  let text =
    #|{"name":"lot","boards":[{"id":"b-2","host":"127.0.0.1","port":5025},{"id":"B-2","host":"127.0.0.1","port":5026}]}
  let result = Ok(@moonscpi.Batch::parse(text)) catch { e => Err(e) }
  assert_true(result is Err(@moonscpi.PlanError(_)))
}

///|
test "batch rejects unsafe IDs and malformed endpoints" {
  for
    entry in [
      "{\"id\":\"../escape\",\"host\":\"localhost\",\"port\":5025}", "{\"id\":\"a:b\",\"host\":\"localhost\",\"port\":5025}",
      "{\"id\":\"a.\",\"host\":\"localhost\",\"port\":5025}", "{\"id\":\"a\",\"host\":\"local host\",\"port\":5025}",
      "{\"id\":\"a\",\"host\":\"localhost\",\"port\":0}", "{\"id\":\"a\",\"host\":\"localhost\",\"port\":65536}",
      "{\"id\":\"a\",\"host\":\"localhost\",\"port\":1.5}", "{\"id\":\"a\",\"host\":\"localhost\",\"port\":5025,\"extra\":0}",
    ] {
    let text = "{\"name\":\"x\",\"boards\":[" + entry + "]}"
    let result = Ok(@moonscpi.Batch::parse(text[:])) catch { e => Err(e) }
    assert_true(result is Err(@moonscpi.PlanError(_)))
  }
}

///|
test "batch rejects empty, over-capacity and duplicate-key manifests" {
  let boards = Array::make(
    65, "{\"id\":\"a\",\"host\":\"localhost\",\"port\":5025}",
  )
  let too_many = "{\"name\":\"x\",\"boards\":[" + boards.join(",") + "]}"
  for
    text in [
      "{\"name\":\"x\",\"boards\":[]}", "{\"name\":\"x\",\"name\":\"y\",\"boards\":[]}",
      too_many,
    ] {
    let result = Ok(@moonscpi.Batch::parse(text[:])) catch { e => Err(e) }
    assert_true(result is Err(@moonscpi.PlanError(_)))
  }
}
