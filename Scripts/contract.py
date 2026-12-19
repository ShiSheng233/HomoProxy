"""Offline cross-language contract check. Only the CLI test target is invoked."""
import os, pathlib, subprocess, tempfile
root = pathlib.Path(__file__).resolve().parent.parent
checks = root / ".build/DerivedData/Build/Products/Debug/ViewModelChecks"
with tempfile.TemporaryDirectory(prefix="homoproxy-contract-") as temp:
    subprocess.run([checks, "--encode", temp], check=True, cwd=root)
    subprocess.run([root / "Scripts/build-go.sh", "contract"], cwd=root,
                   env={**os.environ, "HOMOPROXY_OFFLINE_FIXTURES": temp}, check=True)
    subprocess.run([checks, "--decode", temp], check=True, cwd=root)
