"""Inspect the package and exercise its public API and CLI from a cold Moon cache."""

import hashlib
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parents[1]


def main():
    compiler = shutil.which("moon")
    if compiler is None:
        raise RuntimeError("moon is required")
    version = re.search(r'^version = "([^"]+)"', (ROOT / "moon.mod").read_text(), re.M)[1]
    subprocess.run([compiler, "package", "--list"], cwd=ROOT, check=True, timeout=180)
    archive = ROOT / "_build" / "publish" / f"bzhangui-moonscpi-{version}.zip"
    required = {
        "moon.mod", "moon.pkg", "LICENSE", "README.md", "framing.mbt",
        "plan.mbt", "trace.mbt", "measure.mbt", "native/moon.pkg", "native/capture.mbt",
        "cmd/moonscpi/moon.pkg", "cmd/moonscpi/main.mbt",
        "examples/scope.json", "examples/dmm.json", "examples/power.json",
    }
    with tempfile.TemporaryDirectory(prefix="moonscpi-package-") as directory:
        scratch = Path(directory)
        source = scratch / "source"
        consumer = scratch / "consumer"
        consumer.mkdir()
        with zipfile.ZipFile(archive) as package:
            names = package.namelist()
            assert required.issubset(names), required.difference(names)
            assert package.testzip() is None
            for name in names:
                path = PurePosixPath(name)
                assert not path.is_absolute() and ".." not in path.parts
                assert "\\" not in name and ":" not in name
                assert not set(path.parts).intersection({"_build", ".git", ".mooncakes", ".moon-home"})
                assert not name.endswith(".trace.json"), name
            package.extractall(source)
        print(f"PASS archive: {len(names)} entries, SHA-256 {hashlib.sha256(archive.read_bytes()).hexdigest()}",
              flush=True)

        env = os.environ.copy()
        env.setdefault("MOON_TOOLCHAIN_ROOT", str(Path(compiler).resolve().parent.parent))
        env["MOON_HOME"] = str(scratch / "moon-home")
        (scratch / "moon.work").write_text('members = ["consumer", "source"]\n', encoding="utf-8")
        (consumer / "moon.mod").write_text(
            f'name = "smoke/consumer"\nimport {{ "bzhangui/moonscpi@{version}", }}\n',
            encoding="utf-8",
        )
        (consumer / "moon.pkg").write_text('import { "bzhangui/moonscpi" @scpi, }\n', encoding="utf-8")
        (consumer / "consumer.mbt").write_text('''///|
pub fn decodes_voltage() -> Bool raise @scpi.ScpiError {
  @scpi.decode(Text, b"4.98\\n"[:]) is Line("4.98")
}
''', encoding="utf-8")
        (consumer / "consumer_wbtest.mbt").write_text('''///|
test "decode a recorded instrument response across package boundary" {
  assert_true(decodes_voltage())
}
''', encoding="utf-8")
        subprocess.run([compiler, "update"], cwd=consumer, env=env, check=True, timeout=180)
        subprocess.run([compiler, "test", "--target", "all", "--deny-warn", "-p", "smoke/consumer"],
                       cwd=consumer, env=env, check=True, timeout=180)
        executable_dir = scratch / "bin"
        subprocess.run([compiler, "install", "../source/cmd/moonscpi", "--bin", str(executable_dir)],
                       cwd=consumer, env=env, check=True, timeout=180)
        executable = next(path for path in (executable_dir / "moonscpi.exe", executable_dir / "moonscpi")
                          if path.is_file())
        subprocess.run([sys.executable, str(source / "scripts" / "integration.py"),
                        "--binary", str(executable), "--artifacts", str(ROOT / "_build" / "installed-demo")],
                       cwd=consumer, env=env, check=True, timeout=90)
        print("PASS cold-cache install and independent MoonBit consumer", flush=True)


if __name__ == "__main__":
    main()
