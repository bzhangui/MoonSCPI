///|
#derive(Eq, Hash)
struct InstrumentVersion {
  manufacturer : String
  model : String
  firmware : String
}

///|
#derive(Eq, Hash)
struct BaselineSelector {
  board_model : String
  hardware_revision : String
  instrument : InstrumentVersion
}

///|
struct ApprovedBaseline {
  id : String
  selector : BaselineSelector
  sha256 : String
}

///|
struct CatalogRequest {
  path : String
  board_model : String
  hardware_revision : String
}

///|
struct GateBoardIdentity {
  file : String
  baseline : String?
  current : String?
}

///|
fn valid_catalog_text(value : String) -> Bool {
  !value.is_empty() &&
  value.trim() == value[:] &&
  value.length() <= 128 &&
  value.iter().all(char => char >= ' ' && char <= '~' && char != ',')
}

///|
fn catalog_field(
  row : Map[String, Json],
  key : String,
  location : String,
) -> String raise GatePolicyError {
  guard row.get(key) is Some(String(value)) && valid_catalog_text(value) else {
    raise GatePolicyError(
      location + "." + key + " requires nonempty ASCII text",
    )
  }
  value
}

///|
fn parse_catalog(
  source : String,
  path : String,
) -> Map[BaselineSelector, ApprovedBaseline] raise GatePolicyError {
  let json = @json.parse(source[:], reject_duplicate_keys=true) catch {
    error =>
      raise GatePolicyError(
        "invalid baseline catalog " + path + ": " + error.to_string(),
      )
  }
  guard json is Object(doc) &&
    doc.length() == 2 &&
    doc.get("format") is Some(String("moonscpi-baseline-catalog-v1")) &&
    doc.get("entries") is Some(Array(rows)) &&
    !rows.is_empty() &&
    rows.length() <= 256 else {
    raise GatePolicyError(
      "expected a moonscpi-baseline-catalog-v1 object with 1..256 entries: " +
      path,
    )
  }
  let entries = Map([])
  let ids = Map([])
  for index, value in rows {
    let location = path + " entries[" + index.to_string() + "]"
    guard value is Object(row) && row.length() == 7 else {
      raise GatePolicyError(location + " must contain the seven catalog fields")
    }
    let id = catalog_field(row, "id", location)
    let selector : BaselineSelector = {
      board_model: catalog_field(row, "board_model", location),
      hardware_revision: catalog_field(row, "hardware_revision", location),
      instrument: {
        manufacturer: catalog_field(row, "manufacturer", location),
        model: catalog_field(row, "instrument_model", location),
        firmware: catalog_field(row, "firmware", location),
      },
    }
    let sha256 = catalog_field(row, "baseline_sha256", location).to_lower()
    guard valid_sha256(sha256) else {
      raise GatePolicyError(location + " requires a 64-digit baseline SHA-256")
    }
    guard !ids.contains(id) else {
      raise GatePolicyError(location + " duplicate baseline id: " + id)
    }
    guard !entries.contains(selector) else {
      raise GatePolicyError(location + " duplicate baseline selector: " + id)
    }
    ids[id] = true
    entries[selector] = { id, selector, sha256, }
  }
  entries
}

///|
fn InstrumentVersion::description(self : InstrumentVersion) -> String {
  self.manufacturer + "/" + self.model + " firmware " + self.firmware
}

///|
fn parse_instrument_version(
  identity : String?,
  location : String,
) -> InstrumentVersion raise GatePolicyError {
  guard identity is Some(idn) &&
    idn.split(",").to_array() is [brand, model, serial, firmware] else {
    raise GatePolicyError(location + " requires a four-field *IDN? response")
  }
  let manufacturer = brand.trim().to_owned()
  let model = model.trim().to_owned()
  let firmware = firmware.trim().to_owned()
  guard !serial.trim().is_empty() &&
    valid_catalog_text(manufacturer) &&
    valid_catalog_text(model) &&
    valid_catalog_text(firmware) else {
    raise GatePolicyError(location + " has unusable *IDN? identity fields")
  }
  { manufacturer, model, firmware, }
}

///|
async fn CatalogRequest::select(
  self : CatalogRequest,
  boards : Array[GateBoardIdentity],
) -> ApprovedBaseline {
  guard valid_catalog_text(self.board_model) &&
    valid_catalog_text(self.hardware_revision) else {
    raise GatePolicyError("provide a valid board model and hardware revision")
  }
  let source = read_text(self.path, 131072) catch {
    error =>
      raise GatePolicyError(
        "cannot read baseline catalog " +
        self.path +
        ": " +
        failure_message(error),
      )
  }
  let catalog = parse_catalog(source, self.path)
  // A verified batch always contains at least one board.
  let first = boards[0]
  let instrument = parse_instrument_version(
    first.current,
    first.file + " current",
  )
  let selector : BaselineSelector = {
    board_model: self.board_model,
    hardware_revision: self.hardware_revision,
    instrument,
  }
  guard catalog.get(selector) is Some(entry) else {
    raise GatePolicyError(
      "no approved baseline for " +
      selector.board_model +
      " hardware " +
      selector.hardware_revision +
      " with " +
      instrument.description(),
    )
  }
  for board in boards {
    for side in [("baseline", board.baseline), ("current", board.current)] {
      let (name, identity) = side
      let location = board.file + " " + name
      let observed = parse_instrument_version(identity, location)
      guard observed == instrument else {
        raise GatePolicyError(
          location +
          " instrument mismatch for " +
          entry.id +
          ": expected " +
          instrument.description() +
          ", observed " +
          observed.description(),
        )
      }
    }
  }
  entry
}

///|
fn ApprovedBaseline::properties(
  self : ApprovedBaseline,
) -> Array[(String, String)] {
  [
    ("id", self.id),
    ("board_model", self.selector.board_model),
    ("hardware_revision", self.selector.hardware_revision),
    ("manufacturer", self.selector.instrument.manufacturer),
    ("instrument_model", self.selector.instrument.model),
    ("firmware", self.selector.instrument.firmware),
    ("baseline_sha256", self.sha256),
  ]
}
