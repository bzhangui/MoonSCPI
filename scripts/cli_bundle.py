"""Package and test the native CLI on the current operating system."""

import argparse
import hashlib
import os
from pathlib import Path
import platform
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo


ROOT = Path(__file__).resolve().parents[1]


def write_member(archive, name, data, mode):
    entry = ZipInfo(name)
    entry.create_system = 3
    entry.external_attr = (stat.S_IFREG | mode) << 16
    archive.writestr(entry, data, compress_type=ZIP_DEFLATED)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "_build" / "cli-dist")
    args = parser.parse_args()
    system = platform.system().lower()
    if system not in {"windows", "linux"}:
        parser.error("native CLI bundles support Windows and Linux")
    arch = platform.machine().lower()
    if arch == "amd64":
        arch = "x86_64"
    version = re.search(r'^version = "([^"]+)"', (ROOT / "moon.mod").read_text(), re.M)[1]
    build = ROOT / "_build" / "native" / "release" / "build" / "cmd" / "moonscpi"
    binary = next((path for path in (build / "moonscpi.exe", build / "moonscpi") if path.is_file()), None)
    if binary is None:
        parser.error("build the release Native CLI before packaging")
    toolchain = os.environ.get("MOON_TOOLCHAIN_ROOT")
    if toolchain is None:
        moon = shutil.which("moon")
        if moon is None:
            parser.error("set MOON_TOOLCHAIN_ROOT to the toolchain used for the build")
        toolchain = str(Path(moon).resolve().parent.parent)
    core = Path(toolchain) / "lib" / "core"
    notices = {
        "licenses/APACHE-2.0.txt": (core / "LICENSE").read_bytes(),
        "licenses/MoonBit-core-NOTICE.txt": (core / "NOTICE").read_bytes(),
    }
    target = "moonscpi.exe" if system == "windows" else "moonscpi"
    files = [
        ROOT / "LICENSE", ROOT / "README.md", ROOT / "moon.mod",
        ROOT / "scripts" / "integration.py", ROOT / "scripts" / "team_checks.py",
        ROOT / "scripts" / "handover_checks.py", ROOT / "scripts" / "screen_checks.py",
        ROOT / "scripts" / "interval_checks.py", ROOT / "scripts" / "followup_checks.py",
        ROOT / "scripts" / "chain_checks.py",
        ROOT / "scripts" / "diagnosis_checks.py",
        ROOT / "scripts" / "confirmation_checks.py",
        ROOT / "scripts" / "trail_checks.py",
        ROOT / "scripts" / "lot_checks.py", ROOT / "scripts" / "recovery_checks.py",
        ROOT / "scripts" / "readiness_checks.py", ROOT / "scripts" / "series_checks.py",
        ROOT / "scripts" / "transport_checks.py", ROOT / "scripts" / "visa_bridge.py",
        ROOT / "scripts" / "matrix_checks.py", ROOT / "scripts" / "quality_checks.py",
        *sorted((ROOT / "docs").glob("*.md")), ROOT / "docs" / "demo-report.png",
        *sorted((ROOT / "examples").glob("*.json")), *sorted((ROOT / "examples").glob("*.sha256")),
        ROOT / "licenses" / "simdutf-MIT.txt",
    ]
    args.output.mkdir(parents=True, exist_ok=True)
    filename = f"moonscpi-{version}-{system}-{arch}.zip"
    with tempfile.TemporaryDirectory(prefix="moonscpi-bundle-", dir=args.output) as staging:
        bundle = Path(staging) / filename
        with ZipFile(bundle, "w") as archive:
            write_member(archive, target, binary.read_bytes(), 0o755)
            for file in files:
                write_member(archive, file.relative_to(ROOT).as_posix(), file.read_bytes(), 0o644)
            for name, data in notices.items():
                write_member(archive, name, data, 0o644)
        with tempfile.TemporaryDirectory(prefix="moonscpi-standalone-") as fresh:
            consumer = Path(fresh)
            with ZipFile(bundle) as archive:
                assert archive.testzip() is None
                assert set(notices).issubset(archive.namelist())
                archive.extractall(consumer)
            executable = consumer / target
            executable.chmod(0o755)
            result = subprocess.check_output([str(executable), "--version"], cwd=consumer, text=True, timeout=15)
            assert result.strip() == f"moonscpi {version}", result
            subprocess.run(
                [sys.executable, "scripts/integration.py", "--binary", str(executable),
                 "--artifacts", "demo"],
                cwd=consumer, env=dict(os.environ, PYTHONUTF8="1"), check=True, timeout=480,
            )
        digest = hashlib.sha256(bundle.read_bytes()).hexdigest()
        checksum = bundle.with_suffix(".zip.sha256")
        checksum.write_bytes(f"{digest}  {filename}\n".encode("ascii"))
        bundle.replace(args.output / filename)
        checksum.replace(args.output / checksum.name)
    print(f"PASS standalone {system}/{arch}: {filename} SHA-256 {digest}", flush=True)


if __name__ == "__main__":
    main()
