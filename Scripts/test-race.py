"""Run arm64 race tests with the gVisor sleeper CAS operand corrected.

The pinned fork's race_arm64.s loads both operands into R1, then stores R2.
This keeps its TCP dispatchers runnable when idle. No production source,
module cache entry, timeout or race instrumentation is modified here.
"""

import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

module = "github.com/sagernet/gvisor"
broken = "57f050dbe524b2c9bb4f4de2d2d34299dccee5af6655c94afc8e1d821671c396"


def run():
    args = ["go", "test", "-race", "-mod=readonly", *sys.argv[1:]]
    info = json.loads(subprocess.check_output(["go", "mod", "download", "-json", module]))
    source = Path(info["Dir"])
    name = Path("pkg/sync/race_arm64.s")
    original = (source / name).read_bytes()
    if hashlib.sha256(original).hexdigest() != broken:
        # A future dependency revision must pass the same CAS regression
        # test untouched. Never patch unfamiliar assembly.
        return subprocess.call(args)
    with tempfile.TemporaryDirectory(prefix="homoproxy-race-") as directory:
        root = Path(directory)
        # The Go module cache is immutable and does not support overlays.
        # A temporary modfile changes exactly the one dependency under test.
        patched = root / "gvisor"
        shutil.copytree(source, patched, copy_function=shutil.copyfile)
        (patched / name).write_bytes(original.replace(b"MOVD new+16(FP), R1", b"MOVD new+16(FP), R2", 1))
        modfile = root / "race.mod"
        shutil.copyfile("go.mod", modfile)
        shutil.copyfile("go.sum", root / "race.sum")
        subprocess.run(["go", "mod", "edit", f"-modfile={modfile}", f"-replace={module}={patched}"], check=True)
        print(f"Using the arm64 sleeper fix for {module} {info['Version']} in the test copy", flush=True)
        return subprocess.call([*args[:2], f"-modfile={modfile}", *args[2:]])


if __name__ == "__main__":
    sys.exit(run())
