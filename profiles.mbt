///|
priv enum Profile {
  KeysightE36300
  Keithley
  Rigol
  Load8600
  Descriptor(Json, String, String, Map[String, String])
}

///|
pub fn instrument_list() -> Json {
  {
    "keysight-e36300": [
      "Keysight Technologies", "E36311A", "E36312A", "E36313A",
    ],
    "keithley-2000": ["KEITHLEY INSTRUMENTS INC.", "MODEL 2000"],
    "rigol-ds1000z": ["RIGOL TECHNOLOGIES", "DS1054Z", "DS1074Z", "DS1104Z"],
    "bk-8600": ["B&K Precision", "8600", "8601", "8602"],
  }
}

///|
fn profile_from_json(value : Json?) -> Profile? raise ScpiError {
  match value {
    None => None
    Some(String("keysight-e36300")) => Some(KeysightE36300)
    Some(String("keithley-2000")) => Some(Keithley)
    Some(String("rigol-ds1000z")) => Some(Rigol)
    Some(String("bk-8600")) => Some(Load8600)
    Some(Object(fields)) => {
      known(fields, ["format", "manufacturer", "model", "queries"], "profile")
      let brand = required_text(fields, "manufacturer", "profile")
      let model = required_text(fields, "model", "profile")
      guard fields.get("format") is Some(String("moonscpi-profile-v1")) &&
        !brand.contains(",") &&
        !model.contains(",") &&
        fields.get("queries") is Some(Array(items)) &&
        items.length() > 0 &&
        items.length() <= 64 else {
        raise PlanError("invalid custom profile")
      }
      let queries = Map([])
      for item in items {
        let row = object(item, "profile.query")
        known(row, ["query", "unit"], "profile.query")
        let query = query_text(row, "query", "profile").to_upper()
        guard !queries.contains(query) else {
          raise PlanError("duplicate profile query")
        }
        queries[query] = required_text(row, "unit", "profile")
      }
      Some(Descriptor(Json::object(fields), brand, model, queries))
    }
    _ => raise PlanError("unknown instrument profile")
  }
}

///|
fn Profile::scalar_query(
  self : Profile,
  query : String,
  channel : Json?,
  path : String,
) -> (String, String) raise ScpiError {
  let q = query.to_upper()
  if channel is Some(_) && !(self is KeysightE36300) {
    raise PlanError("unexpected channel")
  }
  let invalid = PlanError(path + ": unsupported profile query " + q)
  match self {
    Descriptor(_, _, _, queries) =>
      (
        q,
        match queries.get(q) {
          Some(unit) => unit
          None => raise invalid
        },
      )
    Rigol => raise invalid
    Keithley =>
      match q {
        "READ?" | "FETC?" | "MEAS:VOLT:DC?" => (q, "V")
        "MEAS:CURR:DC?" => (q, "A")
        "MEAS:RES?" => (q, "Ohm")
        _ => raise invalid
      }
    Load8600 =>
      match q {
        "MEAS:VOLT?" => (q, "V")
        "MEAS:CURR?" => (q, "A")
        "MEAS:POW?" => (q, "W")
        _ => raise invalid
      }
    KeysightE36300 => {
      let header = query.to_upper().trim_start(chars=":")
      guard header == "MEAS:VOLT?" || header == "MEAS:CURR?" else {
        raise PlanError(
          path +
          ".query must be MEAS:VOLT? or MEAS:CURR? for the keysight-e36300 profile",
        )
      }
      guard channel is Some(Number(n, repr=_)) &&
        (n == 1.0 || n == 2.0 || n == 3.0) else {
        raise PlanError(
          path +
          ".channel must be the integer 1, 2 or 3 for the keysight-e36300 profile",
        )
      }
      let unit = if header == "MEAS:VOLT?" { "V" } else { "A" }
      (header.to_owned() + " (@" + n.to_int().to_string() + ")", unit)
    }
  }
}

///|
fn Profile::verify_identity(
  self : Profile,
  identity : String,
) -> Unit raise ScpiError {
  match self {
    KeysightE36300 => {
      guard identity.split(",").to_array() is [brand, model, serial, firmware] &&
        brand.trim() == "Keysight Technologies" &&
        ["E36311A", "E36312A", "E36313A"].contains(model.trim().to_owned()) &&
        !serial.trim().is_empty() &&
        !firmware.trim().is_empty() else {
        raise MeasurementError(
          "instrument identification does not match keysight-e36300 (E36311A, E36312A or E36313A)",
        )
      }
    }
    _ => {
      let (maker, models) = match self {
        Keithley => ("KEITHLEY INSTRUMENTS INC.", ["MODEL 2000"])
        Load8600 => ("B&K Precision", ["8600", "8601", "8602"])
        Rigol => ("RIGOL TECHNOLOGIES", ["DS1054Z", "DS1074Z", "DS1104Z"])
        Descriptor(_, brand, device, _) => (brand, [device])
        KeysightE36300 => raise MeasurementError("unexpected profile")
      }
      guard identity.split(",").to_array() is [brand, model, serial, firmware] &&
        brand.trim().to_owned() == maker &&
        models.contains(model.trim().to_owned()) &&
        !serial.trim().is_empty() &&
        !firmware.trim().is_empty() else {
        raise MeasurementError(
          "instrument identification does not match " + maker,
        )
      }
    }
  }
}
