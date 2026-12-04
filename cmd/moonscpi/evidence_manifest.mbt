///|
struct EvidenceRecord {
  path : String
  size : Int32
  digest : String
}

///|
struct EvidenceManifest {
  tool_version : String
  files : Array[EvidenceRecord]
}

///|
fn valid_sha256(digest : String) -> Bool {
  digest.length() == 64 &&
  digest
  .iter()
  .all(char => (char >= '0' && char <= '9') || (char >= 'a' && char <= 'f'))
}

///|
fn compare_evidence_paths(left : String, right : String) -> Int32 {
  for pair in left.iter().zip(right.iter()) {
    let (first, second) = pair
    if first != second {
      return first.to_int() - second.to_int()
    }
  }
  left.length().compare(right.length())
}

///|
fn EvidenceManifest::baseline_sha256(self : EvidenceManifest) -> String {
  let pinned = self.files.filter(file => {
    file.path.has_prefix("baseline/") ||
    file.path == "comparison/tolerances.json"
  })
  pinned.sort_by((left, right) => compare_evidence_paths(left.path, right.path))
  let canonical = StringBuilder()
  canonical.write_string("moonscpi-baseline-v1\n")
  for file in pinned {
    canonical.write_string(
      file.digest + " " + file.size.to_string() + " " + file.path + "\n",
    )
  }
  sha256(@utf8.encode(canonical.to_string()[:])[:])
}

///|
fn EvidenceManifest::to_json(
  self : EvidenceManifest,
  format~ : String = "moonscpi-evidence-v1",
) -> Json {
  let entries = self.files.map(file => {
    Json::object(
      Map([
        ("path", Json(file.path)),
        ("size", Json(file.size)),
        ("sha256", Json(file.digest)),
      ]),
    )
  })
  Json::object(
    Map([
      ("format", Json(format)),
      ("tool_version", Json(self.tool_version)),
      ("files", Json::array(entries)),
    ]),
  )
}

///|
fn EvidenceManifest::parse(
  text : String,
  format~ : String = "moonscpi-evidence-v1",
) -> EvidenceManifest raise UsageError {
  let root = parse_marker(text, "manifest.json", format)
  guard root.length() == 3 &&
    root.get("tool_version") is Some(String(tool_version)) &&
    tool_version.length() <= 32 &&
    evidence_name_valid(tool_version) &&
    !tool_version.contains("/") &&
    root.get("files") is Some(Array(entries)) &&
    !entries.is_empty() &&
    entries.length() < MAX_EVIDENCE_ENTRIES else {
    raise UsageError("invalid evidence manifest")
  }
  let files = []
  let seen : Map[String, Bool] = Map([])
  for item in entries {
    guard item is Object(fields) &&
      fields.length() == 3 &&
      fields.get("path") is Some(String(path)) &&
      evidence_name_valid(path) &&
      path.to_lower() != "manifest.json" &&
      fields.get("size") is Some(Number(size, repr=_)) &&
      size >= 0.0 &&
      size <= MAX_EVIDENCE_BYTES.to_double() &&
      size.to_int().to_double() == size &&
      fields.get("sha256") is Some(String(digest)) &&
      valid_sha256(digest) else {
      raise UsageError("invalid evidence manifest file record")
    }
    let key = path.to_lower()
    guard !seen.contains(key) else {
      raise UsageError("duplicate evidence manifest entry: " + path)
    }
    seen[key] = true
    files.push({ path, size: size.to_int(), digest, })
  }
  { tool_version, files, }
}

///|
fn EvidenceManifest::verify(
  self : EvidenceManifest,
  files : Map[String, Bytes],
) -> Unit raise UsageError {
  let recorded : Map[String, Bool] = Map([])
  for file in self.files {
    guard files.get(file.path) is Some(bytes) else {
      raise UsageError("missing evidence file: " + file.path)
    }
    guard bytes.length() == file.size && sha256(bytes[:]) == file.digest else {
      raise UsageError("evidence SHA-256 mismatch: " + file.path)
    }
    recorded[file.path] = true
  }
  for path, _ in files {
    guard path == "manifest.json" || recorded.contains(path) else {
      raise UsageError("unlisted evidence file: " + path)
    }
  }
}
