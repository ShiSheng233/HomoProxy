"""Static checks only: never execute an app, daemon, system extension or launchctl."""
import pathlib
import plistlib
import re
import subprocess
import sys

root = pathlib.Path(__file__).resolve().parent.parent
app = pathlib.Path(sys.argv[1])
contents = app / "Contents"
bundle_id = "dev.shisheng.homoproxy"
target_id = bundle_id + ".tunnel"
daemon_id = bundle_id + ".gateway"
extension = contents / "Library/SystemExtensions" / (target_id + ".systemextension") / "Contents"


def check(value, detail):
    if not value:
        raise SystemExit(detail)


def plist(path):
    with path.open("rb") as f:
        return plistlib.load(f)


def validate_macho(binary):
    check(binary.is_file(), f"缺少文件 {binary.name}")
    out = subprocess.check_output(
        ["/usr/bin/xcrun", "vtool", "-arch", "arm64", "-show-build", str(binary)], text=True
    )
    check(re.search(r"platform\s+MACOS\b", out) and re.search(r"minos\s+26\.0(?:\.0)?\s", out),
          f"{binary.name} 最低系统版本或架构不正确")


info = plist(contents / "Info.plist")
plugin = plist(extension / "Info.plist")
launch = plist(contents / "Library/LaunchDaemons" / (daemon_id + ".plist"))
check(info["CFBundleIdentifier"] == bundle_id and info["CFBundlePackageType"] == "APPL", "主程序标识错误")
check(plugin["CFBundleIdentifier"] == target_id and plugin["CFBundlePackageType"] == "SYSX", "扩展标识错误")
for field in ("CFBundleVersion", "CFBundleShortVersionString", "LSMinimumSystemVersion"):
    check(info[field] == plugin[field], f"版本不一致 {field}")
check(launch["Label"] == daemon_id and launch["BundleProgram"] == "Contents/MacOS/homoproxyd", "后台服务位置错误")
check(launch["ProgramArguments"] == ["homoproxyd", "--serve"], "后台启动参数错误")
check(bundle_id in launch["AssociatedBundleIdentifiers"], "后台服务缺少所属应用")
check(plugin["NetworkExtension"]["NEProviderClasses"]["com.apple.networkextension.packet-tunnel"] ==
      "HomoTunnel.PacketTunnelProvider", "未注册本机代理")
for name in ("App", "Tunnel"):
    for config, expected in (("Debug", "packet-tunnel-provider"),
                             ("Release", "packet-tunnel-provider-systemextension")):
        caps = plist(root / "Configs" / (name + "." + config + ".entitlements"))
        check(caps["com.apple.developer.networking.networkextension"] == [expected],
              f"{name} {config} 网络扩展权限不符")
        check("$(TeamIdentifierPrefix)" + bundle_id in caps["com.apple.security.application-groups"], "应用组不匹配")
for binary in (contents / "MacOS" / info["CFBundleExecutable"],
               app / launch["BundleProgram"], extension / "MacOS" / plugin["CFBundleExecutable"]):
    validate_macho(binary)
for asset in ("vendors.tsv", "AppIcon.icns", "ThirdPartyNotices.txt"):
    check((contents / "Resources" / asset).stat().st_size > 10000, f"缺少资源 {asset}")
check((contents / "Resources" / "ThirdPartyNotices.txt").read_bytes() ==
      (root / "Resources" / "ThirdPartyNotices.txt").read_bytes(), "第三方许可文件与源码不一致")
for source in (root / "App").rglob("*.swift"):
    if "RPC" in source.parts:
        continue
    text = source.read_text()
    check("import SwiftUI" not in text, f"{source.name} 包含 SwiftUI")
    check("·" not in text, f"{source.name} 包含多余的分隔符")
print("应用、后台服务、系统扩展、资源与 macOS 26 最低版本检查通过。")
