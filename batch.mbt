///|
pub struct Board {
  id : String
  host : String
  port : Int32
  endpoint : Endpoint
}

///|
pub struct Batch {
  name : String
  boards : Array[Board]
}

///|
pub fn valid_endpoint(host : String, port : Int32) -> Bool {
  !host.is_empty() &&
  host.length() <= 253 &&
  host.iter().all(char => char.to_int() > 32 && char.to_int() != 127) &&
  port >= 1 &&
  port <= 65535
}

///|
fn is_id_char(char : Char) -> Bool {
  ascii_letter(char) || (char >= '0' && char <= '9')
}

///|
fn read_board(value : Json, path : String) -> Board raise ScpiError {
  let fields = object(value, path)
  known(fields, ["id", "host", "port"], path)
  let id = required_text(fields, "id", path)
  guard id.length() <= 48 &&
    id.iter().next() is Some(first) &&
    is_id_char(first) &&
    id.iter().all(char => is_id_char(char) || char == '-' || char == '_') else {
    raise PlanError(
      path +
      ".id must be 1..48 ASCII letters, digits, hyphens or underscores and start with a letter or digit",
    )
  }
  guard fields.get("host") is Some(String(host)) &&
    fields.get("port") is Some(Number(port, repr=_)) &&
    port >= 1.0 &&
    port <= 65535.0 &&
    port == port.to_int().to_double() &&
    valid_endpoint(host, port.to_int()) else {
    raise PlanError(
      path + " requires a host and an integer port from 1 to 65535",
    )
  }
  {
    id,
    host,
    port: port.to_int(),
    endpoint: Endpoint::tcp(host, port.to_int()),
  }
}

///|
/// Verify every endpoint and archive ID before making any instrument connection.
pub fn Batch::parse(text : StringView) -> Batch raise ScpiError {
  let value = @json.parse(text, reject_duplicate_keys=true) catch {
    error => raise PlanError(error.to_string())
  }
  let fields = object(value, "batch")
  known(fields, ["name", "boards"], "batch")
  let name = required_text(fields, "name", "batch")
  guard fields.get("boards") is Some(Array(entries)) &&
    !entries.is_empty() &&
    entries.length() <= 64 else {
    raise PlanError("batch.boards must contain 1..64 boards")
  }
  let boards = []
  let seen : Map[String, Bool] = Map([])
  for index, entry in entries {
    let board = read_board(entry, "batch.boards[" + index.to_string() + "]")
    let key = board.id.to_lower()
    guard !seen.contains(key) else {
      raise PlanError(
        "duplicate batch board id (case-insensitive): " + board.id,
      )
    }
    seen[key] = true
    boards.push(board)
  }
  { name, boards, }
}
