///|
const CONFIG_DEMO_PLAN =
  #|{"name":"Configured DMM sampling","expected_idn":"MoonSCPI,SimDMM,DEMO,1.0","session_timeout_ms":1500,"configuration_checks":[{"name":"function","query":"CONF?","equals":"VOLT:DC"},{"name":"range","query":"SENS:VOLT:DC:RANG?","min":9,"max":11},{"name":"samples","query":"SAMP:COUN?","min":3,"max":3}],"steps":[{"kind":"scalar","name":"initial_voltage","query":"READ?","unit":"V","min":4.95,"max":5.05},{"kind":"scalar-list","name":"buffer","query":"FETC?","samples":3,"unit":"V","min":4.95,"max":5.05,"timeout_ms":900}]}

///|
const CONFIG_DEMO_TIMEOUT = 500

///|
enum DemoDmmBehavior {
  Configured
  RangeRejected
  RangeChanged
  VoltageRegressed
  SlowBuffer
  QueryStall
  SessionStall
  PartialClose
}

///|
struct ConfigDemoCase {
  id : String
  behavior : DemoDmmBehavior
  outcome : String
  status : Int32
  diagnostic : String?
}

///|
fn config_demo_cases() -> Array[ConfigDemoCase] {
  [
    {
      id: "normal",
      behavior: Configured,
      outcome: "passed",
      status: 0,
      diagnostic: None,
    },
    {
      id: "config-rejected",
      behavior: RangeRejected,
      outcome: "configuration_mismatch",
      status: 1,
      diagnostic: Some("configuration range"),
    },
    {
      id: "config-changed",
      behavior: RangeChanged,
      outcome: "configuration_changed",
      status: 1,
      diagnostic: None,
    },
    {
      id: "regression",
      behavior: VoltageRegressed,
      outcome: "regression",
      status: 2,
      diagnostic: None,
    },
    {
      id: "slow-query",
      behavior: SlowBuffer,
      outcome: "passed",
      status: 0,
      diagnostic: None,
    },
    {
      id: "query-timeout",
      behavior: QueryStall,
      outcome: "timeout",
      status: 1,
      diagnostic: Some("query deadline"),
    },
    {
      id: "session-timeout",
      behavior: SessionStall,
      outcome: "timeout",
      status: 1,
      diagnostic: Some("session deadline"),
    },
    {
      id: "partial-close",
      behavior: PartialClose,
      outcome: "disconnected",
      status: 1,
      diagnostic: Some("received_bytes=4"),
    },
  ]
}

///|
async fn serve_demo_dmm(
  stream : @socket.Tcp,
  behavior : DemoDmmBehavior,
) -> Unit {
  while @aio.with_timeout(10000, () => read_sim_query(stream)) is Some(query) {
    let response = match query {
      "*IDN?" => b"MoonSCPI,SimDMM,DEMO,1.0\r\n"
      "CONF?" => b"VOLT:DC\r\n"
      "SENS:VOLT:DC:RANG?" if behavior is RangeRejected => b"100\n"
      "SENS:VOLT:DC:RANG?" if behavior is RangeChanged => b"11\n"
      "SENS:VOLT:DC:RANG?" if behavior is SlowBuffer => b"1.0E+1\n"
      "SENS:VOLT:DC:RANG?" => b"10\n"
      "SAMP:COUN?" => b"3\n"
      "READ?" => b"5.0\n"
      "FETC?" if behavior is VoltageRegressed => b"5.001,5.25,5.000\r\n"
      "FETC?" => b"5.001,4.999,5.000\r\n"
      _ =>
        raise UsageError(
          "configured meter received an unexpected query: " + query,
        )
    }
    if behavior is SessionStall &&
      ["CONF?", "SENS:VOLT:DC:RANG?", "SAMP:COUN?"].contains(query) {
      @aio.sleep(350)
    }
    if query == "FETC?" {
      match behavior {
        SlowBuffer => @aio.sleep(650)
        QueryStall | SessionStall | PartialClose => {
          stream.write(b"5.0,")
          if !(behavior is PartialClose) {
            ignore(stream.read_some(max_len=1))
          }
          return
        }
        _ => ()
      }
    }
    stream.write(response)
  }
}

///|
fn config_demo_address(id : String, port : Int32) -> Map[String, Json] {
  Map([("id", Json(id)), ("host", Json("127.0.0.1")), ("port", Json(port))])
}

///|
async fn demo_config_baseline(
  folder : String,
  plan : @scpi.Plan,
  cases : Array[ConfigDemoCase],
) -> String {
  let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer server.close()
  let name = "instrument-configuration-baseline"
  let board_data = cases.map(item => {
    Json::object(config_demo_address(item.id, server.addr.port()))
  })
  let source = Json::object(
    Map([("name", Json(name)), ("boards", Json::array(board_data))]),
  ).stringify()
  let batch = @scpi.Batch::parse(source[:])
  let baseline = folder + "/baseline"
  let directory = open_batch_output(baseline, CONFIG_DEMO_PLAN, source)
  defer directory.close()
  let started = @env.now()
  let results : Array[BoardResult] = @aio.with_task_group(group => {
    group.spawn_bg(() => {
      for _ in cases {
        let (stream, _) = @aio.with_timeout(10000, () => server.accept())
        defer stream.close()
        serve_demo_dmm(stream, Configured)
      }
    })
    let captured = []
    for index, board in batch.boards {
      captured.push(
        measure_board(
          plan,
          CONFIG_DEMO_PLAN,
          board,
          source,
          index,
          started,
          baseline,
          CONFIG_DEMO_TIMEOUT,
        ),
      )
    }
    captured
  })
  let (status, _) = write_batch_result(
    directory,
    baseline,
    name,
    results,
    started,
    CONFIG_DEMO_TIMEOUT,
    "capture",
  )
  guard status == 0 else {
    raise UsageError("configured meter baseline failed")
  }
  let writer = EvidenceWriter::new()
  let before = writer.load_source("baseline", baseline)
  let after = writer.load_source("current", baseline)
  let (zip, manifest, _) = writer.finish(before, after, b"{\"V\":0.01}")
  write_file_atomically(folder + "/baseline.zip", zip)
  manifest.baseline_sha256()
}

///|
async fn configuration_demo(folder : String) -> Int32 {
  let directory = new_output_directory(folder)
  defer directory.close()
  let cases = config_demo_cases()
  let plan = @scpi.Plan::parse(CONFIG_DEMO_PLAN[:])
  write_artifact(directory, "plan.json", CONFIG_DEMO_PLAN)
  write_artifact(
    directory,
    "requests.json",
    plan.describe_requests().stringify() + "\n",
  )
  let baseline = demo_config_baseline(folder, plan, cases)
  let catalog = Json::object(
    Map([
      ("format", Json("moonscpi-baseline-catalog-v1")),
      (
        "entries",
        Json::array([
          Json::object(
            Map([
              ("id", Json("configured-dmm")),
              ("board_model", Json("DemoDUT")),
              ("hardware_revision", Json("A")),
              ("manufacturer", Json("MoonSCPI")),
              ("instrument_model", Json("SimDMM")),
              ("firmware", Json("1.0")),
              ("baseline_sha256", Json(baseline)),
            ]),
          ),
        ]),
      ),
    ]),
  )
  write_artifact(directory, "catalog.json", catalog.stringify() + "\n")
  let catalog_path = folder + "/catalog.json"
  let archive = folder + "/work-order"
  let status = @aio.with_task_group(group => {
    let boards = []
    for item in cases {
      let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
      group.spawn_bg(() => {
        defer server.close()
        let (stream, _) = @aio.with_timeout(15000, () => server.accept())
        defer stream.close()
        serve_demo_dmm(stream, item.behavior)
      })
      let fields = config_demo_address(item.id, server.addr.port())
      fields["serial"] = Json(item.id)
      fields["dut_firmware"] = Json("sim-1.0")
      boards.push(Json::object(fields))
    }
    let job = Json::object(
      Map([
        ("format", Json("moonscpi-job-v1")),
        ("work_order", Json("WO-CONFIG-SIM")),
        ("timeout_ms", Json(CONFIG_DEMO_TIMEOUT)),
        (
          "groups",
          Json::array([
            Json::object(
              Map([
                ("id", Json("dmm")),
                ("baseline_id", Json("configured-dmm")),
                ("baseline_zip", Json(folder + "/baseline.zip")),
                ("boards", Json::array(boards)),
              ]),
            ),
          ]),
        ),
      ]),
    )
    write_artifact(directory, "job.json", job.stringify() + "\n")
    run_job(folder + "/job.json", catalog_path, archive, emit=false)
  })
  // The work order contains intentional failures. Recompute its data from raw evidence.
  let report = load_job_proof(
    job_reader(archive),
    catalog_path,
    with_history=false,
  )
  guard status == 1 && report.groups[0].boards.length() == cases.length() else {
    raise UsageError("unexpected configured meter work order status")
  }
  let checks = []
  for index, item in cases {
    let row = report.groups[0].boards[index]
    guard row.board == item.id &&
      row.outcome == item.outcome &&
      row.status == item.status else {
      raise UsageError(
        "unexpected work order outcome: " +
        row.board +
        " returned " +
        row.outcome,
      )
    }
    if item.diagnostic is Some(expected) {
      guard row.reason is Some(reason) && reason.contains(expected) else {
        raise UsageError("unexpected simulator diagnostic: " + row.board)
      }
    }
    checks.push({
      name: item.id,
      issue: None,
      output: Some("work-order/group-dmm/evidence.zip!" + row.comparison),
    })
  }
  write_artifact(
    directory,
    "junit.xml",
    junit_suite("Configured DMM work order", checks),
  )
  let summary = Json::object(
    Map([
      ("format", Json("moonscpi-config-demo-v1")),
      ("tool_version", Json(VERSION)),
      ("passed", Json(checks.length())),
      ("work_order_status", Json(status)),
      ("work_order", report.json()),
    ]),
  )
  publish_manifest(directory, folder, "summary.json", summary)
  line(summary.stringify())
  0
}
