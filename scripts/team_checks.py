"""Independent fixtures for the 1.0 lab, simulator, review and trend workflow."""

from contextlib import contextmanager
import json
from pathlib import Path
from queue import Queue
import shutil
import subprocess
import threading
from zipfile import ZIP_STORED, ZipFile


ROOT = Path(__file__).resolve().parents[1]


def write_json(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return path


@contextmanager
def instrument(binary, root, profile, *, sessions=1, fault="none", drift=0.0):
    config = write_json(root / f"sim-{profile}-{fault}.json", dict(
        format="moonscpi-simulator-v1", profile=profile, port=0,
        sessions=sessions, fault=fault, drift=drift,
    ))
    with subprocess.Popen(
        [str(binary), "simulate", str(config)], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        text=True, encoding="utf-8",
    ) as process:
        ready = Queue()
        reader = threading.Thread(target=lambda: ready.put(process.stdout.readline()), daemon=True)
        reader.start()
        try:
            address = json.loads(ready.get(timeout=10))
            reader.join(timeout=1)
            assert address["host"] == "127.0.0.1" and 0 < address["port"] <= 65535
            yield address["host"], address["port"]
            output, errors = process.communicate(timeout=10)
            assert process.returncode == 0 and not output and not errors, (profile, fault, errors)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=5)


def check_simulator(binary, root, call):
    for name, values in [("power", [4.98, 0.25]), ("dmm", [5.001, 4.999, 5.0]),
                         ("scope", [-0.25, 0.25, 0.85, -0.45, -0.15])]:
        with instrument(binary, root, name) as endpoint:
            report = json.loads(call(binary, "run", ROOT / "examples" / f"{name}.json", *endpoint).stdout)
        assert len(report["readings"]) == len(values)
        assert all(abs(row["value"] - expected) < 1e-10 for row, expected in zip(report["readings"], values))
    for fault, diagnostic in [("timeout", "TimeoutError"), ("identity", "identification"),
                              ("truncated", "connection closed")]:
        with instrument(binary, root, "scope", fault=fault) as endpoint:
            report = json.loads(call(binary, "run", ROOT / "examples" / "scope.json", *endpoint,
                                     "--timeout-ms", 500, status=1).stdout)
        assert diagnostic.lower() in report["failure"].lower(), (fault, report["failure"])
        assert report["readings"] == []
    with instrument(binary, root, "power", drift=0.25) as endpoint:
        report = json.loads(call(binary, "run", ROOT / "examples" / "power.json", *endpoint, status=2).stdout)
    assert not report["readings"][0]["passed"] and report["readings"][1]["passed"]
    lower = write_json(root / "new-user-plan.json", dict(name="user plan", steps=[
        dict(kind="scalar", name="supplied", query="meas:volt?", unit="V"),
    ]))
    with instrument(binary, root, "power") as endpoint:
        report = json.loads(call(binary, "run", lower, *endpoint).stdout)
    assert report["readings"][0]["value"] == 4.98
    print("PASS MoonBit simulator: voltage, DMM, waveform, identity mismatch, timeout, truncation and drift")


def check_portable_lab(binary, root, artifacts, catalog, call):
    pack = root / "team-kit"
    moved = root / "independent lab"
    proof = root / "independent proof"
    approvals = json.loads(catalog.read_bytes())["entries"]
    with instrument(binary, root, "power", sessions=3) as regular, instrument(
        binary, root, "power-pro", sessions=2,
    ) as pro:
        groups = []
        sources = []
        for name, endpoint, approval, ids in zip(("regular", "pro"), (regular, pro), approvals, ("ABC", "AB")):
            template = root / f"source-{name}.zip"
            shutil.copyfile(artifacts / "gate" / f"catalog-{name}.zip", template)
            sources.append(template)
            groups.append(dict(
                id=name, baseline_id=approval["id"], baseline_zip=str(template),
                boards=[dict(id=f"Bench-{slot}", host=endpoint[0], port=endpoint[1],
                             serial=f"={name}-{slot}", dut_firmware="dut-<v2>")
                        for slot in ids],
            ))
        source = write_json(root / "team-job.json", dict(
            format="moonscpi-job-v1", work_order="WO-TEAM-FRESH", timeout_ms=1500, groups=groups,
        ))
        packed = json.loads(call(binary, "lab-pack", source, "--catalog", catalog, "--output-dir", pack).stdout)
        assert [group["boards"] for group in packed["groups"]] == [3, 2]
        shutil.move(pack, moved)
        for path in sources:
            path.unlink()
        portable = json.loads((moved / "job.json").read_bytes())
        assert [group["baseline_zip"] for group in portable["groups"]] == [
            "group-regular/baseline.zip", "group-pro/baseline.zip",
        ]
        assert json.loads(call(binary, "lab-check", ".", cwd=moved).stdout) == packed
        db = moved / "catalog.json"
        original = db.read_bytes()
        db.write_bytes(original.replace(b"SimPSU", b"AltPSU", 1))
        invalid = call(binary, "lab-check", ".", cwd=moved, status=1)
        assert "SHA-256 mismatch: catalog.json" in invalid.stderr
        db.write_bytes(original)
        result = json.loads(call(binary, "job-run", "job.json", "--catalog", "catalog.json",
                                 "--output-dir", proof, cwd=moved).stdout)
        assert result["passed"] == 5
    print("PASS lab pack: validates configuration and digests, runs five boards from an independent directory")
    return proof, packed, moved


def check_baseline_review(binary, root, artifacts, catalog, call):
    idn = "railboard-a-psu-1.0"
    before = artifacts / "gate" / "catalog-regular.zip"
    plan = json.loads((ROOT / "examples" / "power.json").read_bytes())
    plan["steps"][0]["max"] = 5.15
    config = write_json(root / "candidate-plan.json", plan)
    tolerances = write_json(root / "candidate-tolerance.json", {"V": 0.05, "A": 0.02})
    batch = root / "candidate-batch"
    new = root / "candidate.zip"
    with instrument(binary, root, "power", sessions=3, drift=0.03) as (host, port):
        addresses = write_json(root / "candidate-list.json", dict(
            name="candidate", boards=[dict(id=f"Bench-{slot}", host=host, port=port) for slot in "ABC"],
        ))
        call(binary, "batch", config, addresses, batch)
    call(binary, "bundle", batch, batch, new, "--tolerances", tolerances)
    args = [before, new, "--catalog", catalog, "--baseline-id", idn]
    review = json.loads(call(binary, "baseline-review", *args).stdout)
    assert review["plan_changed"] and review["tolerances_changed"]
    assert review["candidate_tolerances"]["V"] == 0.05
    assert review["measurement_comparison"]["changed"] == 3
    approval = root / "approval"
    opts = ["--new-id", "railboard-a-psu-1.0-r2", "--approved-by", "QA fixture",
            "--reason", "Verify plan and tolerance review", "--output-dir", approval]
    repacked = root / "candidate-repacked.zip"
    with ZipFile(new) as reviewed, ZipFile(repacked, "w", compression=ZIP_STORED) as replacement:
        for name in reversed(reviewed.namelist()):
            replacement.writestr(name, reviewed.read(name))
    error = call(binary, "baseline-promote", before, repacked, *args[2:],
                 "--review-sha256", review["review_sha256"], *opts, status=1)
    assert "review fingerprint mismatch" in error.stderr and not approval.exists()
    saved = json.loads(call(binary, "baseline-promote", *args, "--review-sha256", review["review_sha256"],
                            *opts).stdout)
    assert saved["review"] == review and saved["approved"]["baseline_sha256"] == review["candidate_sha256"]
    assert (approval / "previous.zip").read_bytes() == before.read_bytes()
    assert (approval / "baseline.zip").read_bytes() == new.read_bytes()
    assert (approval / "previous-catalog.json").read_bytes() == catalog.read_bytes()
    for name, evidence, policy in [
        ("historic", approval / "previous.zip", approval / "previous-catalog.json"),
        ("promoted", approval / "baseline.zip", approval / "catalog.json"),
    ]:
        result = json.loads(call(binary, "bundle-gate", evidence, "--catalog", policy,
                                 "--board-model", "RailBoard", "--hardware-revision", "A",
                                 "--junit", root / f"{name}.xml").stdout)
        assert result["passed"] == 3
    print("PASS baseline promotion: review fingerprint, old policy comparison and both retained baselines")
    return saved, approval


def check_team_workflow(binary, artifacts, root, call):
    artifacts = artifacts.resolve()
    catalog = ROOT / "examples" / "baseline-catalog.json"
    check_simulator(binary, root, call)
    proof, pack, lab = check_portable_lab(binary, root, artifacts, catalog, call)
    approval, promoted = check_baseline_review(binary, root, artifacts, catalog, call)
    orders = [artifacts / "work-order", artifacts / "recovery/proof.zip", proof]
    trend = json.loads(call(binary, "job-trend", "--catalog", catalog, *orders).stdout)
    assert {row["reason"] for row in trend["incomparable"]} == {
        "dut_firmware_changed", "timeout", "identity_mismatch",
    }
    series = next(row for row in trend["series"]
                  if row["scope"]["board_model"] == "RailBoard" and row["scope"]["dut_firmware"] == "dut-<v2>")
    assert [point["order"] for point in series["orders"]] == [0, 1, 2]
    assert [round(point["pass_rate"], 4) for point in series["orders"]] == [0.3333, 1, 1]
    assert series["orders"][-1]["readings"][0]["unit"] == "V"
    assert series["orders"][-1]["readings"][0]["min"] == 4.98
    assert series["orders"][-1]["readings"][0]["samples"] == 3
    duplicate = call(binary, "job-trend", "--catalog", catalog, orders[0], orders[0], status=1)
    assert "duplicate work order snapshot" in duplicate.stderr
    destination = artifacts / "team"
    destination.mkdir(exist_ok=True)
    write_json(destination / "lab-check.json", pack)
    write_json(destination / "baseline-approval.json", approval)
    write_json(destination / "trend.json", trend)
    shutil.copytree(lab, destination / "lab", dirs_exist_ok=True)
    shutil.copytree(promoted, destination / "baseline-history", dirs_exist_ok=True)
    portable = root / "team-proof.zip"
    call(binary, "job-pack", proof, "--catalog", catalog, "--output", portable)
    call(binary, "job-verify-zip", portable, "--catalog", catalog)
    shutil.copyfile(portable, destination / "work-order.zip")
    print("PASS trend: three verified orders, scoped pass rates, reading ranges and incomparable reasons")
