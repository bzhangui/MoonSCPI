///|
const BENCH_DEMO_PLAN =
  #|{"format":"moonscpi-bench-plan-v1","name":"5 V rail","max_window_ms":300,"roles":{"supply":{"name":"Supply terminal","expected_idn":"MoonSCPI,SimPSU,DEMO,1.0","configuration_checks":[{"name":"output","query":"OUTP?","equals":"1"}],"steps":[{"kind":"scalar","name":"voltage","query":"MEAS:VOLT?","unit":"V"}]},"meter":{"name":"Load terminal","expected_idn":"MoonSCPI,SimDMM,DEMO,1.0","configuration_checks":[{"name":"mode","query":"CONF?","equals":"VOLT:DC"},{"name":"range","query":"RANG?","min":9,"max":11}],"steps":[{"kind":"scalar-list","name":"voltage","query":"FETC?","samples":3,"unit":"mV"}]},"scope":{"name":"Load ripple","expected_idn":"MoonSCPI,SimScope,DEMO,1.0","configuration_checks":[{"name":"format","query":"WAV:FORM?","equals":"BYTE"}],"steps":[{"kind":"waveform","name":"ripple","preamble":"WAV:PRE?","query":"WAV:DATA?","encoding":"u8","unit":"V"}]}},"metrics":[{"name":"drop","kind":"voltage-drop","supply":{"role":"supply","step":"voltage"},"load":{"role":"meter","step":"voltage"},"max_mv":50,"tolerance_mv":10},{"name":"ripple","kind":"peak-to-peak","source":{"role":"scope","step":"ripple"},"max_mv":50,"tolerance_mv":10}]}

///|
enum BenchDemoFault {
  Nominal
  WrongIdentity
  RejectedConfiguration
  ChangedConfiguration
  TimedOut
  Disconnected
  Stale
  HighDrop
  HighRipple
}

///|
struct BenchDemoWire {
  ready : Map[(Int32, String), Bool]
  completed : Map[(Int32, String), Bool]
  measurements : Map[(Int32, String), Int32]
}

///|
async fn simulate_bench_role(
  stream : @socket.Tcp,
  role : String,
  round : Int32,
  fault : BenchDemoFault,
  wire : BenchDemoWire,
) -> Unit {
  let key = (round, role)
  while @aio.with_timeout(10000, () => read_sim_query(stream)) is Some(query) {
    let (reply, final_check, measurement) = match (role, query) {
      ("supply", "*IDN?") => (b"MoonSCPI,SimPSU,DEMO,1.0\n", false, false)
      ("meter", "*IDN?") => (b"MoonSCPI,SimDMM,DEMO,1.0\n", false, false)
      ("scope", "*IDN?") if fault is WrongIdentity =>
        (b"MoonSCPI,Unexpected,DEMO,1.0\n", false, false)
      ("scope", "*IDN?") => (b"MoonSCPI,SimScope,DEMO,1.0\n", false, false)
      ("supply", "OUTP?") => (b"1\n", true, false)
      ("meter", "CONF?") => (b"VOLT:DC\n", false, false)
      ("meter", "RANG?") if fault is RejectedConfiguration =>
        (b"100\n", false, false)
      ("meter", "RANG?") if fault is ChangedConfiguration =>
        (b"11\n", true, false)
      ("meter", "RANG?") => (b"10\n", true, false)
      ("scope", "WAV:FORM?") => (b"BYTE\n", true, false)
      ("supply", "MEAS:VOLT?") => (b"5.0\n", false, true)
      ("meter", "FETC?") if fault is HighDrop =>
        (b"4900,4900,4900\n", false, true)
      ("meter", "FETC?") => (b"4980,4980,4980\n", false, true)
      ("scope", "WAV:PRE?") => (b"0,0,4,1,0.001,0,0,0.01,0,0\n", false, true)
      ("scope", "WAV:DATA?") if fault is HighRipple =>
        (b"#14\x00\x02\x05\x08\n", false, true)
      ("scope", "WAV:DATA?") => (b"#14\x00\x01\x02\x03\n", false, true)
      _ => raise UsageError("unexpected " + role + " simulator query: " + query)
    }
    if final_check {
      // The reply is still pending, so a peer must not start measurement early.
      if role == "meter" {
        @aio.sleep(25)
      }
      wire.ready[key] = true
    }
    if measurement {
      guard ["supply", "meter", "scope"]
        .iter()
        .all(name => wire.ready.contains((round, name))) else {
        raise UsageError("measurement before the joint preflight: " + role)
      }
      wire.measurements[key] = wire.measurements.get(key).unwrap_or(0) + 1
      if role == "meter" {
        match fault {
          TimedOut | Disconnected => {
            stream.write(b"4980,")
            if fault is TimedOut {
              ignore(stream.read_some(max_len=1))
            }
            return
          }
          Stale => @aio.sleep(475)
          _ => @aio.sleep(65)
        }
      } else {
        @aio.sleep(65)
      }
      if query != "WAV:PRE?" {
        wire.completed[key] = true
      }
    }
    stream.write(reply)
  }
}

///|
async fn simulated_bench_attempts(
  plan : Bytes,
  fault : BenchDemoFault,
  copies : Int32,
  folder : String,
  label : String,
  previous~ : BenchProof? = None,
) -> Array[BenchProof] {
  let wire : BenchDemoWire = {
    ready: Map([]),
    completed: Map([]),
    measurements: Map([]),
  }
  let proofs = @aio.with_task_group(group => {
    let endpoints = Map([])
    for role in ["supply", "meter", "scope"] {
      let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
      endpoints[role] = Json::object(
        Map([("host", Json("127.0.0.1")), ("port", Json(server.addr.port()))]),
      )
      group.spawn_bg(() => {
        defer server.close()
        for round in 0..<copies {
          let (stream, _) = @aio.with_timeout(10000, () => server.accept())
          defer stream.close()
          if round > 0 {
            guard ["supply", "meter", "scope"]
              .iter()
              .all(name => wire.completed.contains((round - 1, name))) else {
              raise UsageError(
                "shared bench endpoint started another work order early",
              )
            }
          }
          simulate_bench_role(stream, role, round, fault, wire)
        }
      })
    }
    let layout = json_bytes(
      Json::object(
        Map([
          ("format", Json("moonscpi-bench-layout-v1")),
          ("roles", Json::object(endpoints)),
        ]),
      ),
    )
    write_file_atomically(folder + "/" + label + "-layout.json", layout)
    let tasks : Array[async () -> BenchProof] = []
    for index in 0..<copies {
      let output = folder +
        "/" +
        label +
        (if index == 0 { "" } else { "-second" }) +
        ".zip"
      tasks.push(async fn() {
        run_bench_attempt(plan, layout, output, 800, previous)
      })
    }
    @aio.all(tasks[:])
  })
  if fault is WrongIdentity || fault is RejectedConfiguration {
    guard wire.measurements.is_empty() else {
      raise UsageError("blocked bench sent a measurement query")
    }
  }
  proofs
}

///|
fn record_bench_demo(
  rows : Array[Json],
  name : String,
  status : Int32,
  expected : Int32,
  detail : String,
) -> Unit raise UsageError {
  guard status == expected else {
    raise UsageError("unexpected bench demo result for " + name + ": " + detail)
  }
  rows.push(
    Json::object(
      Map([
        ("case", Json(name)),
        ("expected_exit", Json(expected)),
        ("observed_exit", Json(status)),
        ("detail", Json(detail)),
      ]),
    ),
  )
}

///|
async fn bench_demo_tamper(source : Bytes, path : String) -> Unit {
  let files = read_evidence_zip(source[:])
  let forged = EvidenceWriter::new()
  for name, bytes in files {
    if name == "manifest.json" {
      continue
    }
    forged.add(
      name,
      if name == "report.json" {
        b"{\"status\":0}\n"[:]
      } else {
        bytes[:]
      },
    )
  }
  let manifest : EvidenceManifest = {
    tool_version: VERSION,
    files: forged.records,
  }
  forged.zip.insert(
    "manifest.json",
    json_bytes(manifest.to_json(format=BENCH_EVIDENCE_FORMAT))[:],
    compression=Store,
  )
  write_file_atomically(
    path,
    @zip.write(forged.zip, max_output_bytes=MAX_EVIDENCE_BYTES, fast_store=true),
  )
}

///|
async fn multi_bench_demo(folder : String) -> Int32 {
  let directory = new_output_directory(folder)
  defer directory.close()
  let plan = @utf8.encode(BENCH_DEMO_PLAN[:])
  write_artifact(directory, "plan.json", BENCH_DEMO_PLAN)
  let rows = []
  let cases : Array[(String, BenchDemoFault, Int32, Int32)] = [
    ("normal", Nominal, 0, 0),
    ("identity", WrongIdentity, 1, 1),
    ("configuration-rejected", RejectedConfiguration, 1, 1),
    ("configuration-changed", ChangedConfiguration, 0, 1),
    ("timeout", TimedOut, 1, 1),
    ("disconnect", Disconnected, 1, 1),
    ("stale", Stale, 1, 1),
    ("drop", HighDrop, 2, 2),
    ("ripple", HighRipple, 2, 2),
  ]
  let baseline_path = folder + "/normal.zip"
  for item in cases {
    let (name, fault, expected_report, expected_gate) = item
    ignore(simulated_bench_attempts(plan, fault, 1, folder, name))
    let baseline = bench_read_proof(
      read_bytes(baseline_path, MAX_EVIDENCE_BYTES),
    )
    let proof = bench_read_proof(
      read_bytes(folder + "/" + name + ".zip", MAX_EVIDENCE_BYTES),
    )
    guard proof.report.status == expected_report else {
      raise UsageError("unexpected measurement status: " + name)
    }
    let (status, comparison) = baseline.plan.compare(
      baseline.report,
      proof.report,
    )
    record_bench_demo(rows, name, status, expected_gate, comparison.stringify())
    write_file_atomically(
      folder + "/" + name + "-gate.json",
      json_bytes(comparison),
    )
  }
  let shared = simulated_bench_attempts(
    plan,
    Nominal,
    2,
    folder,
    "shared-endpoint",
  )
  guard shared
    .iter()
    .all(proof => proof.report.status == 0 && proof.number == 1) else {
    raise UsageError("unexpected shared-endpoint report")
  }
  record_bench_demo(
    rows, "shared-endpoint", 0, 0, "both work orders completed on the same endpoints",
  )
  let parent = bench_read_proof(
    read_bytes(folder + "/disconnect.zip", MAX_EVIDENCE_BYTES),
  )
  let attempts = simulated_bench_attempts(
    plan,
    Nominal,
    1,
    folder,
    "retest",
    previous=Some(parent),
  )
  let retest = attempts[0]
  guard retest.parent == Some(parent.digest) &&
    retest.number == 2 &&
    retest.report.measurements.iter().all(metric => metric.status == 0) else {
    raise UsageError("unexpected bench retest proof")
  }
  record_bench_demo(
    rows,
    "retest",
    retest.report.status,
    0,
    "new complete capture references failed attempt",
  )
  let relocated = folder + "/relocated"
  @fs.mkdir(relocated[:], permission=0o700)
  let data = read_bytes(folder + "/retest.zip", MAX_EVIDENCE_BYTES)
  write_file_atomically(relocated + "/retest.zip", data)
  write_file_atomically(
    relocated + "/disconnect.zip",
    read_bytes(folder + "/disconnect.zip", MAX_EVIDENCE_BYTES),
  )
  let moved = bench_read_proof(
    read_bytes(relocated + "/retest.zip", MAX_EVIDENCE_BYTES),
  )
  guard moved.json() == retest.json() else {
    raise UsageError("relocated bench proof changed")
  }
  record_bench_demo(
    rows,
    "relocated",
    moved.report.status,
    0,
    "recomputed results match the source proof",
  )
  let altered = folder + "/tampered.zip"
  bench_demo_tamper(data, altered)
  let (detected, detail) = try {
    ignore(bench_read_proof(read_bytes(altered, MAX_EVIDENCE_BYTES)))
    (0, "altered report accepted")
  } catch {
    error if @aio.is_being_cancelled() => raise error
    error => (1, failure_message(error))
  }
  guard detail.contains("report.json") else {
    raise UsageError("unexpected tamper result: " + detail)
  }
  record_bench_demo(rows, "tampered", detected, 1, detail)
  let summary = Json::object(
    Map([
      ("format", Json("moonscpi-bench-demo-v1")),
      ("tool_version", Json(VERSION)),
      ("passed", Json(rows.length())),
      ("cases", Json::array(rows)),
    ]),
  )
  let names = cases.map(item => item.0)
  for name in ["shared-endpoint", "retest", "relocated", "tampered"] {
    names.push(name)
  }
  let junit = junit_suite(
    "Multi-instrument bench simulation",
    names.map(name => {
      let path = if name == "relocated" {
        "relocated/retest.zip"
      } else {
        name + ".zip"
      }
      { name, issue: None, output: Some(path), }
    }),
  )
  write_artifact(directory, "junit.xml", junit)
  publish_manifest(directory, folder, "summary.json", summary)
  line(summary.stringify())
  0
}
