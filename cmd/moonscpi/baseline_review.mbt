///|
struct BaselineReview {
  previous : Bytes
  candidate : Bytes
  catalog_source : Bytes
  catalog : Map[BaselineSelector, ApprovedBaseline]
  approval : ApprovedBaseline
  candidate_pin : String
  review_pin : String
  result : Json
}

///|
fn ApprovedBaseline::json(self : ApprovedBaseline) -> Json {
  Json::object(
    Map::from_array(self.properties().map(pair => (pair.0, Json(pair.1)))),
  )
}

///|
async fn review_baseline(
  before : String,
  after : String,
  catalog_path : String,
  id : String,
) -> BaselineReview {
  let catalog_source = read_bytes(catalog_path, 131072)
  let catalog = parse_catalog(
    @utf8.decode(catalog_source[:], ignore_bom=true),
    catalog_path,
  )
  guard catalog.values().find_first(entry => entry.id == id) is Some(approval) else {
    raise UsageError("unknown approved baseline: " + id)
  }
  let previous = read_bytes(before, MAX_EVIDENCE_BYTES)
  let candidate = read_bytes(after, MAX_EVIDENCE_BYTES)
  let original = inspect_evidence_bytes(previous, (_, _) => ())
  let updated = inspect_evidence_bytes(candidate, (_, _) => ())
  guard original.manifest.baseline_sha256() == approval.sha256 else {
    raise UsageError(
      "previous baseline fingerprint does not match the catalog: " + id,
    )
  }
  let candidate_pin = updated.manifest.baseline_sha256()
  let older : EvidenceReader = { files: original.files, visited: Map([]), }
  let newer : EvidenceReader = { files: updated.files, visited: Map([]), }
  let baseline = older.load_batch("baseline")
  let current = newer.load_batch("baseline")
  for pair in align_boards(baseline.batch, current.batch) {
    let (board, left, right) = pair
    guard left is Some(left) && right is Some(right) else {
      raise UsageError(
        "baseline review requires the same board slots: " + board,
      )
    }
    check_baseline_board(
      baseline,
      left,
      approval.selector.instrument,
      "previous",
    )
    check_baseline_board(
      current,
      right,
      approval.selector.instrument,
      "candidate",
    )
  }
  let before_limits = older.get("comparison/tolerances.json", 65536)
  let after_limits = newer.get("comparison/tolerances.json", 65536)
  let tolerances = @scpi.Tolerances::parse(
    @utf8.decode(before_limits[:], ignore_bom=true)[:],
  )
  let diff : BatchDiff = { baseline, current, tolerances, }
  let measurements = []
  let (_, summary) = diff.compute("previous", "candidate", VERSION, (_, report) => {
    measurements.push(report)
  })
  let before_plan = older.get("baseline/plan.json", 131072)
  let after_plan = newer.get("baseline/plan.json", 131072)
  let fields = Map([
    ("format", Json("moonscpi-baseline-review-v1")),
    ("previous", approval.json()),
    ("candidate_sha256", Json(candidate_pin)),
    ("previous_zip_sha256", Json(original.zip_sha256)),
    ("candidate_zip_sha256", Json(updated.zip_sha256)),
    ("plan_changed", Json(before_plan != after_plan)),
    ("tolerances_changed", Json(before_limits != after_limits)),
    (
      "before_plan",
      @json.parse(@utf8.decode(before_plan[:], ignore_bom=true)[:]),
    ),
    (
      "candidate_plan",
      @json.parse(@utf8.decode(after_plan[:], ignore_bom=true)[:]),
    ),
    (
      "before_tolerances",
      @json.parse(@utf8.decode(before_limits[:], ignore_bom=true)[:]),
    ),
    (
      "candidate_tolerances",
      @json.parse(@utf8.decode(after_limits[:], ignore_bom=true)[:]),
    ),
    ("measurement_comparison", summary),
    ("board_comparisons", Json::array(measurements)),
  ])
  let review_pin = sha256(json_bytes(Json::object(fields))[:])
  fields["review_sha256"] = Json(review_pin)
  let result = Json::object(fields)
  {
    previous,
    candidate,
    catalog_source,
    catalog,
    approval,
    candidate_pin,
    review_pin,
    result,
  }
}

///|
async fn BaselineReview::promote(
  self : BaselineReview,
  review_pin : String,
  new_id : String,
  reviewer : String,
  reason : String,
  destination : String,
) -> Int32 {
  guard review_pin.to_lower() == self.review_pin else {
    raise UsageError(
      "review fingerprint mismatch; review the exact inputs again",
    )
  }
  guard self.candidate_pin != self.approval.sha256 else {
    raise UsageError("candidate fingerprint is already approved")
  }
  guard valid_catalog_text(new_id) &&
    !self.catalog.values().any(entry => entry.id == new_id) else {
    raise UsageError("use a new unique baseline ID")
  }
  let review_fields = Map([
    ("reviewer", Json(reviewer)),
    ("reason", Json(reason)),
  ])
  ignore(job_text(review_fields, "reviewer", "approval"))
  ignore(job_text(review_fields, "reason", "approval"))
  let approved : ApprovedBaseline = {
    id: new_id,
    selector: self.approval.selector,
    sha256: self.candidate_pin,
  }
  self.catalog[approved.selector] = approved
  let catalog = Json::object(
    Map([
      ("format", Json("moonscpi-baseline-catalog-v1")),
      (
        "entries",
        Json::array(
          self.catalog.values().map(ApprovedBaseline::json).to_array(),
        ),
      ),
    ]),
  )
  let result = Json::object(
    Map([
      ("format", Json("moonscpi-baseline-approval-v1")),
      ("reviewer", Json(reviewer)),
      ("reason", Json(reason)),
      ("approved", approved.json()),
      ("review", self.result),
    ]),
  )
  let directory = new_output_directory(destination)
  defer directory.close()
  write_file_atomically(destination + "/previous.zip", self.previous)
  write_file_atomically(destination + "/baseline.zip", self.candidate)
  write_file_atomically(
    destination + "/previous-catalog.json",
    self.catalog_source,
  )
  write_artifact(directory, "catalog.json", catalog.stringify() + "\n")
  publish_manifest(directory, destination, "approval.json", result)
  line(result.stringify())
  0
}
