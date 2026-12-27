"""Rebuild and replay authentic v0.8 and v0.9 work orders with the current CLI."""

import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
from zipfile import ZipFile


ROOT = Path(__file__).resolve().parents[1]
VERSIONS = {
    "0.8.0": "15ccd30c22ea4961d08dfef3608d14636641720c",
    "0.9.0": "27401f73882829429ef956f4c7260b5d2d2112e3",
}


def cli_at(source):
    directory = source / "_build/native/release/build/cmd/moonscpi"
    return next(path for path in (directory / "moonscpi.exe", directory / "moonscpi") if path.is_file())


def main():
    current = cli_at(ROOT)
    catalog = ROOT / "examples/baseline-catalog.json"
    results = []
    with tempfile.TemporaryDirectory(prefix="moonscpi-versions-") as temporary:
        scratch = Path(temporary)
        for version, commit in VERSIONS.items():
            archive = scratch / f"{version}.zip"
            old = scratch / version
            subprocess.run(["git", "archive", "--format=zip", "--output", str(archive), commit],
                           cwd=ROOT, check=True, timeout=30)
            with ZipFile(archive) as snapshot:
                snapshot.extractall(old)
            # Frozen v0.8/v0.9 sources predate warning 102 (pub_struct_all_private).
            # Keep other warnings fatal and leave the current build fully strict.
            subprocess.run(["moon", "build", "--release", "--target", "native",
                            "--warn-list=-102", "--deny-warn", "cmd/moonscpi"],
                           cwd=old, check=True, timeout=180)
            historical = cli_at(old)
            demo = old / "_build" / "compat-demo"
            subprocess.run([sys.executable, "scripts/integration.py", "--binary", str(historical),
                            "--artifacts", str(demo)], cwd=old, check=True, timeout=120)
            if version == "0.8.0":
                input_path = demo / "work-order"
                command = "job-verify"
                summary = (input_path / "summary.json").read_bytes()
            else:
                input_path = demo / "recovery" / "proof.zip"
                command = "job-verify-zip"
                with ZipFile(input_path) as proof:
                    summary = proof.read("summary.json")
            # Verify with just the historic proof and the current approved catalog.
            isolated = scratch / f"isolated-{version}"
            isolated.mkdir()
            replay = subprocess.run([str(current), command, str(input_path), "--catalog", str(catalog)],
                                    cwd=isolated, capture_output=True, text=True, encoding="utf-8", timeout=20)
            expected = json.loads(summary)
            assert replay.returncode == expected["status"] and not replay.stderr, replay
            assert json.loads(replay.stdout) == expected
            results.append(dict(version=version, commit=commit, format=expected["format"],
                                result=expected["status"], summary_sha256=hashlib.sha256(summary).hexdigest()))
            print(f"PASS v{version} authentic {expected['format']} replay", flush=True)
    output = ROOT / "_build/team-compatibility.json"
    output.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
