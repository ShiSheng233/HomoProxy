"""Probe the debug compiler path for previews without opening Xcode's canvas.

Run after make build. This is a simulation of the injected literal calls, not a
rendering test. It deliberately never executes the app or network extension.
"""
from pathlib import Path
import shlex
import subprocess
import tempfile


def output(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT).strip()


root = Path(__file__).resolve().parent.parent
build = root / ".build/DerivedData/Build"
objects = build / "Intermediates.noindex/HomoProxy.build/Debug/HomoProxy.build/Objects-normal/arm64"
files = [Path(line) for line in (objects / "HomoProxy.SwiftFileList").read_text().splitlines()]
sdk = output("xcrun", "--sdk", "macosx", "--show-sdk-path")
toolchain = Path(output("xcrun", "--find", "swiftc")).parent.parent
host = toolchain / "lib/swift/host"
cache = root / ".cache/preview-clang"
flags = shlex.split(output("xcrun", "swiftc", "-###", "-typecheck", "-target", "arm64-apple-macos26.0",
                         "-sdk", sdk, str(files[0])))
plugins = flags[flags.index("-external-plugin-path"):]
common = ["xcrun", "swiftc", "-frontend", "-typecheck", "-target", "arm64-apple-macos26.0",
          "-swift-version", "5", "-module-name", "HomoProxy", "-sdk", sdk, "-D", "DEBUG",
          "-module-cache-path", str(cache), "-I", str(build / "Products/Debug"),
          "-F", str(build / "Products/Debug/PackageFrameworks"), *plugins]
# gRPC's Swift modules depend on Clang modules supplied by Swift packages.
checkouts = build.parent / "SourcePackages/checkouts"
for package in ("swift-nio", "swift-atomics", "swift-nio-ssl", "swift-crypto"):
    for module in sorted((checkouts / package).glob("Sources/*/include/module.modulemap")):
        common.extend(["-Xcc", f"-fmodule-map-file={module}"])
for module in sorted((build / "Intermediates.noindex/GeneratedModuleMaps").glob("CGRPC*.modulemap")):
    common.extend(["-Xcc", f"-fmodule-map-file={module}"])
if "SWIFT_ENABLE_EXPLICIT_MODULES: NO" not in (root / "project.yml").read_text():
    raise SystemExit("Check the AppKit preview module-loading setting.")
with tempfile.TemporaryDirectory(prefix="HomoProxyPreviewCheck-") as directory:
    helper = Path(directory) / "PreviewInputs"
    subprocess.run(["xcrun", "swiftc", "-module-cache-path", str(cache), "-I", str(host), "-L", str(host),
                    "-Xlinker", "-rpath", "-Xlinker", str(host), str(root / "Tests/PreviewInputs.swift"),
                    "-o", str(helper)], check=True)
    count = 0
    inputs = []
    for source in files:
        text = source.read_text()
        if "#Preview(" not in text:
            inputs.append(str(source))
            continue
        generated = Path(directory) / source.name
        with generated.open("w") as target:
            subprocess.run([helper,source],stdout=target,check=True)
        inputs.extend(["-primary-file",str(generated)])
        count += text.count("#Preview(")
    if not count:
        raise SystemExit("No AppKit previews found")
    subprocess.run([*common,*inputs],check=True)
    print(f"{count} 个 AppKit 预览通过模拟编译检查。")
