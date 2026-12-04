///|
const MAX_EVIDENCE_BYTES = 134217728

///|
const MAX_EVIDENCE_ENTRIES = 600

///|
fn evidence_name_valid(name : String) -> Bool {
  !name.is_empty() &&
  name.length() <= 120 &&
  name
  .split("/")
  .all(part => {
    !part.is_empty() &&
    part != "." &&
    part != ".." &&
    !part.has_suffix(".") &&
    part
    .iter()
    .all(char => {
      (char >= 'a' && char <= 'z') ||
      (char >= 'A' && char <= 'Z') ||
      (char >= '0' && char <= '9') ||
      char == '-' ||
      char == '_' ||
      char == '.'
    })
  })
}

///|
fn sha256(data : BytesView) -> String {
  @hex.encode(Bytes::from_array(@crypto.sha256(data))[:])
}

///|
fn evidence_slice(
  data : BytesView,
  range : @zip.ReadRange,
) -> BytesView raise UsageError {
  let offset = range.offset()
  let length = range.length()
  let size = data.length().to_uint64()
  guard offset <= size && length >= 0 && length.to_uint64() <= size - offset else {
    raise UsageError("invalid ZIP read range")
  }
  let start = offset.to_int()
  data[start:start + length]
}

///|
fn evidence_directory(bytes : BytesView) -> @zip.Directory raise {
  let reader = @zip.DirectoryReader(
    bytes.length().to_uint64(),
    limits=@zip.DirectoryLimits(
      max_directory_bytes=1048576UL,
      max_entries=MAX_EVIDENCE_ENTRIES.to_uint64(),
    ),
  )
  for input = (b"" : BytesView) {
    match reader.advance(input) {
      NeedRead(range) => continue evidence_slice(bytes, range)
      Done(directory) => break directory
    }
  }
}

///|
fn decode_zip_entry(
  bytes : BytesView,
  directory : @zip.Directory,
  index : Int32,
) -> Bytes raise {
  let entry = directory.entries()[index]
  let reader = directory.open_entry(
    index,
    limits=@zip.EntryReadLimits(max_output_bytes=entry.uncompressed_size()),
  )
  let chunk = FixedArray::make(65536, b'\x00')
  let content = @buffer.Buffer(capacity=entry.uncompressed_size().to_int())
  for input = (b"" : BytesView) {
    let step = reader.step(input, chunk.mut_view())
    content.write_bytesview(
      Bytes::from_array(chunk[:reader.last_produced()])[:],
    )
    match step {
      Done => break content.to_bytes()
      NeedRead(range) => continue evidence_slice(bytes, range)
      NeedMoreOutput => continue b""
    }
  }
}

///|
fn read_evidence_zip(bytes : BytesView) -> Map[String, Bytes] raise {
  let directory = evidence_directory(bytes)
  let names : Map[String, Bool] = Map([])
  let mut total = 0UL
  for entry in directory.entries() {
    let name = entry.name()
    let kind = (entry.external_attributes() >> 16) & 0xf000U
    let regular = entry.creator_system() != 3 || kind == 0U || kind == 0x8000U
    guard evidence_name_valid(name) && regular && !entry.is_directory() else {
      raise UsageError("unsafe ZIP member: " + name)
    }
    let key = name.to_lower()
    guard !names.contains(key) else {
      raise UsageError("duplicate ZIP member: " + name)
    }
    names[key] = true
    let size = entry.uncompressed_size()
    guard size <= MAX_EVIDENCE_BYTES.to_uint64() - total else {
      raise UsageError("evidence ZIP exceeds uncompressed limit at " + name)
    }
    total += size
  }
  let files = Map([])
  for index, entry in directory.entries() {
    let name = entry.name()
    let data = decode_zip_entry(bytes, directory, index) catch {
      error =>
        raise UsageError(
          "cannot read ZIP member " + name + ": " + error.to_string(),
        )
    }
    files[name] = data
  }
  files
}
