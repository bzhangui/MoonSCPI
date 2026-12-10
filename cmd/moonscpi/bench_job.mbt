///|
struct JobDut {
  serial : String
  firmware : String
}

///|
struct JobGroup {
  id : String
  approval : ApprovedBaseline
  source : String
  batch : @scpi.Batch
  batch_source : String
  duts : Map[String, JobDut]
}

///|
struct BenchJob {
  work_order : String
  timeout_ms : Int32
  groups : Array[JobGroup]
}

///|
fn job_fields(
  value : Json,
  names : Array[String],
  location : String,
) -> Map[String, Json] raise UsageError {
  guard value is Object(fields) &&
    fields.length() == names.length() &&
    names.all(key => fields.contains(key)) else {
    raise UsageError(location + " requires fields " + names.join(", "))
  }
  fields
}

///|
fn job_text(
  fields : Map[String, Json],
  key : String,
  location : String,
) -> String raise UsageError {
  guard fields.get(key) is Some(String(text)) &&
    !text.trim().is_empty() &&
    text.length() <= 1024 &&
    text.iter().all(char => char >= ' ' && char != '\u007f') else {
    raise UsageError(location + "." + key + " requires nonempty text")
  }
  text
}

///|
fn valid_group_id(id : String) -> Bool {
  id.length() <= 40 &&
  id
  .iter()
  .all(char => {
    (char >= 'a' && char <= 'z') ||
    (char >= 'A' && char <= 'Z') ||
    (char >= '0' && char <= '9') ||
    char == '-' ||
    char == '_'
  })
}

///|
fn read_job_group(
  value : Json,
  approvals : Map[String, ApprovedBaseline],
  location : String,
) -> JobGroup raise {
  let fields = job_fields(
    value,
    ["id", "baseline_id", "baseline_zip", "boards"],
    location,
  )
  let id = job_text(fields, "id", location)
  guard valid_group_id(id) else {
    raise UsageError(
      location +
      ".id must contain at most 40 ASCII letters, digits, hyphens or underscores",
    )
  }
  let key = job_text(fields, "baseline_id", location)
  guard approvals.get(key) is Some(approval) else {
    raise UsageError(location + " has no approved baseline named " + key)
  }
  let source = job_text(fields, "baseline_zip", location)
  guard fields["boards"] is Array(boards) &&
    boards.length() >= 1 &&
    boards.length() <= 64 else {
    raise UsageError(location + ".boards must have 1..64 entries")
  }
  let duts = Map([])
  let endpoints = []
  for index, item in boards {
    let path = location + ".boards[" + index.to_string() + "]"
    let fields = job_fields(
      item,
      ["id", "host", "port", "serial", "dut_firmware"],
      path,
    )
    let board = job_text(fields, "id", path)
    duts[board] = {
      serial: job_text(fields, "serial", path),
      firmware: job_text(fields, "dut_firmware", path),
    }
    endpoints.push(
      Json::object(
        Map([
          ("id", Json(board)),
          ("host", fields["host"]),
          ("port", fields["port"]),
        ]),
      ),
    )
  }
  let batch_source = Json::object(
      Map([("name", Json(id)), ("boards", Json::array(endpoints))]),
    ).stringify() +
    "\n"
  let batch = @scpi.Batch::parse(batch_source[:])
  { id, approval, source, batch, batch_source, duts, }
}

///|
async fn load_job(bytes : Bytes, catalog_path : String) -> BenchJob {
  let catalog = parse_catalog(read_text(catalog_path, 131072), catalog_path)
  parse_job(bytes, catalog)
}

///|
fn parse_job(
  bytes : Bytes,
  catalog : Map[BaselineSelector, ApprovedBaseline],
) -> BenchJob raise {
  let source = @utf8.decode(bytes[:], ignore_bom=true)
  let approvals = Map([])
  for _, entry in catalog {
    approvals[entry.id] = entry
  }
  let json = @json.parse(source[:], reject_duplicate_keys=true)
  let fields = job_fields(
    json,
    ["format", "work_order", "timeout_ms", "groups"],
    "job",
  )
  guard fields["format"] is String("moonscpi-job-v1") &&
    fields["timeout_ms"] is Number(timeout, repr=_) &&
    timeout >= 1.0 &&
    timeout <= 60000.0 &&
    timeout.to_int().to_double() == timeout &&
    fields["groups"] is Array(groups) &&
    groups.length() >= 1 &&
    groups.length() <= 16 else {
    raise UsageError(
      "expected moonscpi-job-v1 with a timeout of 1..60000 ms and 1..16 groups",
    )
  }
  let work_order = job_text(fields, "work_order", "job")
  let seen_groups = Map([])
  let prepared = []
  for index, value in groups {
    let group = read_job_group(
      value,
      approvals,
      "job.groups[" + index.to_string() + "]",
    )
    let key = group.id.to_lower()
    guard !seen_groups.contains(key) else {
      raise UsageError("duplicate group ID: " + group.id)
    }
    seen_groups[key] = true
    prepared.push(group)
  }
  { work_order, timeout_ms: timeout.to_int(), groups: prepared, }
}

///|
fn JobGroup::folder(self : JobGroup) -> String {
  "group-" + self.id
}

///|
async fn probe_instrument(
  host : String,
  port : Int32,
  timeout_ms : Int32,
) -> Int32 {
  let identity = @runner.identify(host, port~, timeout_ms~)
  let instrument = parse_instrument_version(Some(identity), "*IDN?")
  line(
    Json::object(
      Map([
        ("format", Json("moonscpi-probe-v1")),
        ("idn", Json(identity)),
        ("manufacturer", Json(instrument.manufacturer)),
        ("instrument_model", Json(instrument.model)),
        ("firmware", Json(instrument.firmware)),
      ]),
    ).stringify(),
  )
  0
}
