"""Static checks only: never execute an app, daemon, system extension or launchctl."""
import json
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


def validate_packet_service(launch, plugin):
    # The two services must be separate children of one App Group. Only an
    # unsigned test build may have no expanded TeamIdentifierPrefix.
    services = launch.get("MachServices")
    check(isinstance(services, dict) and len(services) == 1, "缺少本机代理通信服务")
    name, enabled = next(iter(services.items()))
    match = re.fullmatch(r"([A-Z0-9]{10})\." + re.escape(bundle_id) + r"\.packets", name)
    check(match and enabled is True, "本机代理通信服务名称错误")
    provider = plugin["NetworkExtension"].get("NEMachServiceName")
    expected = f"{match[1]}.{bundle_id}.service"
    check(provider == expected or (match[1] == "UNSIGNED00" and provider == bundle_id + ".service"),
          "网络扩展与后台服务的应用组不一致")


def validate_forwarder(binary):
    # Reject a stale build even when the source project no longer declares
    # the old Go archive. Check our own exported bridge and module markers.
    image = binary.read_bytes()
    check(not any(marker in image for marker in
                  (b"HPTunnelStartFlow", b"HPTunnelInput", b"github.com/sagernet/sing-box")),
          "网络扩展仍包含独立的代理内核")
    project = (root / "project.yml").read_text()
    check("libhptunnel" not in project and "SystemExtension/BridgingHeader.h" not in project
          and not (root / "SystemExtension/BridgingHeader.h").exists(),
          "网络扩展仍依赖旧版代理头文件或静态库")
    for pattern in ("libhptunnel.*", "BridgingHeader.h"):
        check(not any(extension.rglob(pattern)), "网络扩展打包了旧版代理文件")


info = plist(contents / "Info.plist")
plugin = plist(extension / "Info.plist")
launch = plist(contents / "Library/LaunchDaemons" / (daemon_id + ".plist"))
check(info["CFBundleIdentifier"] == bundle_id and info["CFBundlePackageType"] == "APPL", "主程序标识错误")
check(info.get("CFBundleDisplayName") == "HomoProxy", "应用显示名称错误")
check(info.get("LSApplicationCategoryType") == "public.app-category.utilities", "应用分类错误")
check(info.get("CFBundleDevelopmentRegion") == plugin.get("CFBundleDevelopmentRegion") == "zh_CN",
      "应用或扩展的默认语言错误")
check(plugin["CFBundleIdentifier"] == target_id and plugin["CFBundlePackageType"] == "SYSX", "扩展标识错误")
for field in ("CFBundleVersion", "CFBundleShortVersionString", "LSMinimumSystemVersion"):
    check(info[field] == plugin[field], f"版本不一致 {field}")
check(launch["Label"] == daemon_id and launch["BundleProgram"] == "Contents/MacOS/homoproxyd", "后台服务位置错误")
check(launch["ProgramArguments"] == ["homoproxyd", "--serve"], "后台启动参数错误")
check(bundle_id in launch["AssociatedBundleIdentifiers"], "后台服务缺少所属应用")
check(plugin["NetworkExtension"]["NEProviderClasses"]["com.apple.networkextension.packet-tunnel"] ==
      "HomoTunnel.PacketTunnelProvider", "未注册本机代理")
validate_packet_service(launch, plugin)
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
validate_forwarder(extension / "MacOS" / plugin["CFBundleExecutable"])
check(info.get("CFBundleIconName") == "AppIcon", "主应用未指定 AppIcon")
assets = json.loads(subprocess.check_output(["/usr/bin/assetutil", "--info", contents / "Resources/Assets.car"]))
check(any(item.get("Name") == "AppIcon" and item.get("AssetType") == "IconImageStack" for item in assets),
      "应用中缺少 Icon Composer 分层图标")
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
