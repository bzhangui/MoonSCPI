///|
pub struct MatrixBoard {
  id : String
  model : String
  revision : String
}

///|
pub struct MatrixPoint {
  board : MatrixBoard
  condition : String
  round : Int32
  plan : BenchPlan
  source : String
}

///|
pub struct MatrixPlan {
  name : String
  rounds : Int32
  points : Array[MatrixPoint]
}

///|
fn matrix_id(
  fields : Map[String, Json],
  key : String,
  path : String,
) -> String raise ScpiError {
  let id = required_text(fields, key, path)
  guard id.length() <= 24 &&
    id
    .iter()
    .all(c => {
      (c >= 'A' && c <= 'Z') ||
      (c >= 'a' && c <= 'z') ||
      (c >= '0' && c <= '9') ||
      c == '-' ||
      c == '_'
    }) else {
    raise PlanError(
      path + "." + key + " must be a 1..24 character ASCII identifier",
    )
  }
  id
}

///|
pub fn MatrixPlan::parse(text : StringView) -> MatrixPlan raise ScpiError {
  let value = @json.parse(
    text,
    reject_duplicate_keys=true,
    preserve_number_repr=true,
  ) catch {
    error => raise PlanError(error.to_string())
  }
  let data = object(value, "matrix")
  known(data, ["format", "name", "boards", "conditions", "rounds"], "matrix")
  guard data.get("format") is Some(String("moonscpi-matrix-v1")) &&
    data.get("boards") is Some(Array(board_items)) &&
    data.get("conditions") is Some(Array(condition_items)) &&
    data.get("rounds") is Some(Number(round_count, repr=_)) &&
    round_count >= 1.0 &&
    round_count <= 8.0 &&
    round_count == round_count.to_int().to_double() &&
    !board_items.is_empty() &&
    !condition_items.is_empty() &&
    board_items.length() <= 128 &&
    condition_items.length() <= 128 &&
    board_items.length() * condition_items.length() * round_count.to_int() <=
    128 else {
    raise PlanError(
      "expected a matrix v1 with 1..8 rounds and 1..128 total points",
    )
  }
  let name = required_text(data, "name", "matrix")
  guard name.length() <= 80 else {
    raise PlanError("matrix name exceeds 80 characters")
  }
  let rounds = round_count.to_int()
  let board_ids = Map([])
  let boards = board_items.map(item => {
    let fields = object(item, "matrix board")
    known(fields, ["id", "revision", "model"], "matrix board")
    let id = matrix_id(fields, "id", "matrix board")
    let revision = matrix_id(fields, "revision", "matrix board")
    let key = id.to_lower()
    guard !board_ids.contains(key) else {
      raise PlanError("duplicate matrix board: " + id)
    }
    board_ids[key] = true
    let model = if fields.contains("model") {
      matrix_id(fields, "model", "matrix board")
    } else {
      ""
    }
    { id, revision, model, }
  })
  let condition_ids = Map([])
  let conditions = condition_items.map(item => {
    let fields = object(item, "matrix condition")
    known(fields, ["id", "plan"], "matrix condition")
    let id = matrix_id(fields, "id", "matrix condition")
    let key = id.to_lower()
    guard !condition_ids.contains(key) else {
      raise PlanError("duplicate matrix condition: " + id)
    }
    condition_ids[key] = true
    guard fields.get("plan") is Some(Object(entries)) else {
      raise PlanError("matrix condition must include a bench plan: " + id)
    }
    let plan = BenchPlan::from_tree(Json::object(entries))
    guard plan.roles
      .iter()
      .any(role => !role.plan.configuration_checks.is_empty()) else {
      raise PlanError("matrix condition lacks a configuration preflight: " + id)
    }
    (id, entries)
  })
  let points = []
  for board in boards {
    for condition in conditions {
      let (id, entries) = condition
      for index in 0..<rounds {
        let round = index + 1
        let fields = Map([])
        for field, value in entries {
          fields[field] = value
        }
        fields["name"] = Json(
          name +
          " / " +
          (if board.model == "" { "" } else { board.model + " / " }) +
          board.id +
          " / " +
          board.revision +
          " / " +
          id +
          " / " +
          round.to_string(),
        )
        let source = Json::object(fields).stringify() + "\n"
        points.push({
          board,
          condition: id,
          round,
          plan: BenchPlan::parse(source[:]),
          source,
        })
      }
    }
  }
  { name, rounds, points, }
}

///|
pub fn MatrixPlan::find(
  self : MatrixPlan,
  board : String,
  condition : String,
  round : Int32,
) -> Int32? {
  for index, point in self.points {
    if point.board.id == board &&
      point.condition == condition &&
      point.round == round {
      return Some(index)
    }
  }
  None
}

///|
pub fn MatrixPoint::label(self : MatrixPoint) -> String {
  self.board.id + "/" + self.condition + "/" + self.round.to_string()
}

///|
pub struct MatrixSummary {
  status : Int32
  passed : Int32
  failed : Int32
  blocked : Int32
  missing : Int32
  statistics : Array[Json]
}

///|
pub fn MatrixPlan::summarize(
  self : MatrixPlan,
  reports : Array[BenchReport?],
) -> MatrixSummary raise ScpiError {
  guard reports.length() == self.points.length() else {
    raise PlanError("matrix report count does not match the plan")
  }
  let mut passed = 0
  let mut failed = 0
  let mut blocked = 0
  let mut missing = 0
  for index, report in reports {
    match report {
      None => missing += 1
      Some(report) => {
        guard report.name == self.points[index].plan.name else {
          raise PlanError(
            "matrix report does not match " + self.points[index].label(),
          )
        }
        match report.status {
          0 => passed += 1
          2 => failed += 1
          _ => blocked += 1
        }
      }
    }
  }
  let statistics = []
  for start = 0; start < self.points.length(); start = start + self.rounds {
    let point = self.points[start]
    for metric in point.plan.metrics {
      let values : Array[Double] = []
      for index in start..<(start + self.rounds) {
        if reports[index] is Some(report) && report.status != 1 {
          for measurement in report.measurements {
            if measurement.name == metric.name &&
              measurement.value_mv is Some(value) {
              values.push(value)
            }
          }
        }
      }
      values.sort_by((a, b) => a.compare(b))
      let (median, maximum, spread) = if values.is_empty() {
        (Json::null(), Json::null(), Json::null())
      } else {
        let count = values.length()
        let median = values[(count - 1) / 2] / 2.0 + values[count / 2] / 2.0
        let maximum = values[count - 1]
        (Json(median), Json(maximum), Json(maximum - values[0]))
      }
      statistics.push(
        Json::object(
          Map([
            ("board", Json(point.board.id)),
            ("revision", Json(point.board.revision)),
            ("condition", Json(point.condition)),
            ("metric", Json(metric.name)),
            ("samples", Json(values.length())),
            ("median_mv", median),
            ("max_mv", maximum),
            ("spread_mv", spread),
          ]),
        ),
      )
    }
  }
  let status = if missing + blocked > 0 {
    1
  } else if failed > 0 {
    2
  } else {
    0
  }
  { status, passed, failed, blocked, missing, statistics, }
}
