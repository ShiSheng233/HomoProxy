#!/usr/bin/env python3
"""Prepare the local, signed release for the private Homebrew Cask tap."""

from __future__ import annotations

import argparse
import hashlib
import ipaddress
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
from urllib.parse import urlsplit

APP_ID = "dev.shisheng.homoproxy"
SERVICE_ID = APP_ID + ".gateway"
EXTENSION_ID = APP_ID + ".tunnel"
SOCKET = "/var/run/" + SERVICE_ID + ".sock"
APP = "HomoProxy.app"
TEAM = re.compile(r"[A-Z0-9]{10}")
VERSION = re.compile(r"(?:0|[1-9][0-9]{0,7})(?:\.(?:0|[1-9][0-9]{0,7})){1,2}")
ZIP_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]{0,190}\.zip")
TUNNEL_ENTITLEMENT = "packet-tunnel-provider-systemextension"


class ReleaseError(ValueError):
    pass


def require(ok, reason: str):
    if not ok:
        raise ReleaseError(reason)


def public_host(host: str) -> bool:
    host = host.lower()
    blocked = ("localhost", "local", "test", "invalid", "example", "example.org",
               "example.net", "example.com", "home.arpa", "internal", "lan")
    if any(host == suffix or host.endswith("." + suffix) for suffix in blocked):
        return False
    try:
        return ipaddress.ip_address(host).is_global
    except ValueError:
        return ("." in host and len(host) <= 253 and not host.replace(".", "").isdigit()
                and all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
                        for label in host.split(".")))


def https(value: str) -> str:
    # An exact public, permanent URL is embedded as one literal in the Cask.
    # Refuse tokens, shell/Ruby interpolation and temporary signed URLs.
    require(re.fullmatch(r"https://[A-Za-z0-9._~+%:/-]+", value) and len(value) <= 4096,
            "请提供完整且永久有效的 HTTPS 地址，不要包含凭据、查询参数或片段")
    url = urlsplit(value)
    require(url.hostname and public_host(url.hostname) and not url.username
            and url.port in (None, 443) and not url.netloc.endswith(":")
            and all(p not in (".", "..") for p in url.path.split("/")),
            "请使用真实的公开 HTTPS 发布地址和主页")
    require(not re.search(r"%(?![0-9A-Fa-f]{2})", value), "网址编码无效")
    return url.path


def command(*args: str | Path) -> bytes:
    # These fixed vendor tools verify existing signatures or package data.
    # No signing, stapling, installation, launch, or upload action is exposed.
    result = subprocess.run([os.fspath(a) for a in args], capture_output=True,
                            check=False, timeout=300, stdin=subprocess.DEVNULL)
    if result.returncode:
        reason = (result.stderr or result.stdout).decode("utf-8", "replace").strip()
        raise ReleaseError(f"{Path(args[0]).name} 校验或打包失败。{reason[:800]}")
    return result.stdout


def read_plist(path: Path) -> dict:
    require(path.is_file() and not path.is_symlink(), f"缺少 {path.name}")
    with path.open("rb") as handle:
        data = plistlib.load(handle)
    require(isinstance(data, dict), f"{path.name} 内容不正确")
    return data


def verify_binary(binary: Path):
    require(binary.is_file() and not binary.is_symlink() and os.access(binary, os.X_OK),
            f"缺少可执行文件 {binary.name}")
    command("/usr/bin/lipo", binary, "-verify_arch", "arm64")
    target = command("/usr/bin/xcrun", "vtool", "-arch", "arm64",
                     "-show-build", binary).decode("utf-8", "replace")
    minos = re.search(r"^\s*minos\s+([0-9.]+)\s*$", target, re.MULTILINE)
    require(re.search(r"^\s*platform\s+MACOS\s*$", target, re.MULTILINE)
            and minos and tuple(int(n) for n in minos[1].split(".")) <= (26, 0, 0),
            f"{binary.name} 无法确认兼容 macOS 26.0")


def verify_identity(path: Path, identifier: str, team: str):
    # Validate the Developer ID Application leaf, its Apple intermediate and
    # the release team's identifier for *each* independently signed component.
    requirement = (f'=identifier "{identifier}" and anchor apple generic '
                   'and certificate 1[field.1.2.840.113635.100.6.2.6] exists '
                   'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists '
                   f'and certificate leaf[subject.OU] = "{team}"')
    command("/usr/bin/codesign", "--verify", "--strict", "--all-architectures",
            "--test-requirement", requirement, path)
    raw = command("/usr/bin/codesign", "--display", "--xml", "--entitlements", "-", path)
    entitlements = plistlib.loads(raw) if raw else {}
    require(isinstance(entitlements, dict) and not entitlements.get("com.apple.security.get-task-allow"),
            f"{path.name} 使用了开发调试权限")
    if identifier == SERVICE_ID:
        return
    require(TUNNEL_ENTITLEMENT in entitlements.get("com.apple.developer.networking.networkextension", []),
            f"{path.name} 缺少 Network Extension 发布权限")
    if identifier == APP_ID:
        require(entitlements.get("com.apple.developer.system-extension.install") is True,
                "主应用缺少安装系统扩展的权限")
    else:
        require(entitlements.get("com.apple.security.app-sandbox") is True
                and entitlements.get("com.apple.security.network.client") is True,
                "本机代理扩展缺少必要的沙箱或网络权限")


def verify(app: Path, version: str, team: str):
    require(app.name == APP and app.is_dir() and not app.is_symlink(),
            "请选择完整的 HomoProxy.app")
    root = app.resolve()
    for item in app.rglob("*"):
        if item.is_symlink():
            require(not os.path.isabs(os.readlink(item)) and root in item.resolve(strict=True).parents,
                    "应用含指向包外的符号链接")
        elif not (item.is_file() or item.is_dir()):
            raise ReleaseError("应用中存在无法安全打包的特殊文件")
    ext = app / "Contents/Library/SystemExtensions" / (EXTENSION_ID + ".systemextension")
    daemon = app / "Contents/MacOS/homoproxyd"
    launch = read_plist(app / "Contents/Library/LaunchDaemons" / (SERVICE_ID + ".plist"))
    require(launch.get("Label") == SERVICE_ID and launch.get("BundleProgram") == "Contents/MacOS/homoproxyd"
            and launch.get("ProgramArguments") == ["homoproxyd", "--serve"]
            and APP_ID in launch.get("AssociatedBundleIdentifiers", []),
            "后台服务的名称、位置或启动参数与工程不一致")
    build = None
    for bundle, identifier, package in ((app, APP_ID, "APPL"), (ext, EXTENSION_ID, "SYSX")):
        info = read_plist(bundle / "Contents/Info.plist")
        require(info.get("CFBundleIdentifier") == identifier and info.get("CFBundlePackageType") == package,
                f"{bundle.name} 的应用标识或类型不正确")
        require(info.get("CFBundleShortVersionString") == version, f"{bundle.name} 与发布版本不一致")
        number = info.get("CFBundleVersion")
        require(isinstance(number, str) and number and (build is None or number == build),
                "主应用和扩展的内部版本不一致")
        build = number
        require(info.get("LSMinimumSystemVersion") in ("26", "26.0", "26.0.0"),
                f"{bundle.name} 需要声明最低系统为 macOS 26.0")
        executable = info.get("CFBundleExecutable")
        require(executable and isinstance(executable, str) and Path(executable).name == executable,
                f"{bundle.name} 缺少正确的程序名")
        verify_binary(bundle / "Contents/MacOS" / executable)
        verify_identity(bundle, identifier, team)
    verify_binary(daemon)
    verify_identity(daemon, SERVICE_ID, team)
    command("/usr/bin/codesign", "--verify", "--deep", "--strict", "--all-architectures", app)
    command("/usr/bin/xcrun", "stapler", "validate", app)
    command("/usr/bin/syspolicy_check", "distribution", app)


def cask(version: str, url: str, homepage: str, digest: str) -> str:
    # The daemon stays registered even when DHCP alone is paused. Avoid
    # forced quits and destructive uninstall directives in either phase.
    def guard(phase: str) -> str:
        return f'''  {phase} do
    if_path_exists "{SOCKET}" do
      run "/usr/bin/printf",
          args:         ["%s\\n", "请先在 HomoProxy 中停止家庭服务，恢复主路由 DHCP，再移除后台服务并退出。"],
          print_stdout: true
      run "/usr/bin/false"
    end
  end'''

    return f'''cask "homoproxy" do
  version "{version}"
  sha256 "{digest}"

  url "{url}"
  name "HomoProxy"
  desc "Home network proxy and DHCP server"
  homepage "{homepage}"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "HomoProxy.app"

{guard("preflight_steps")}

{guard("uninstall_preflight_steps")}

  caveats <<~EOS
    升级、重装或卸载前，请在 HomoProxy 中停止本机代理和家庭服务。
    恢复主路由器的 DHCP，确认设备重新连接后可上网。
    在“家庭网关”中移除后台服务，再退出应用。
    升级后重新授权。启用家庭服务前，请确认已关闭主路由器的 DHCP。
  EOS
end
'''


def prepare(app: Path, version: str, team: str, url: str, homepage: str, output: Path) -> Path:
    require(VERSION.fullmatch(version), "版本号须与应用一致，例如 1.2.3")
    require(TEAM.fullmatch(team), "请指定签名所属的十位 Team ID")
    name = https(url).split("/")[-1]
    https(homepage)
    require(ZIP_NAME.fullmatch(name), "发布地址须以实际 ZIP 文件名结尾")
    app, output = app.absolute(), output.absolute()
    require(not os.path.lexists(output) and app.resolve() not in output.resolve().parents,
            "请指定一个尚不存在且位于应用包外的输出目录")
    verify(app, version, team)
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".homoproxy-", dir=output.parent) as temp:
        scratch = Path(temp)
        artifacts = scratch / "release"
        (artifacts / "Casks").mkdir(parents=True)
        archive = artifacts / name
        command("/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, archive)
        unpacked = scratch / "unpacked"
        command("/usr/bin/ditto", "-x", "-k", archive, unpacked)
        verify(unpacked / APP, version, team)
        checksum = hashlib.sha256()
        with archive.open("rb") as handle:
            for chunk in iter(lambda: handle.read(1024 * 1024), b""):
                checksum.update(chunk)
        digest = checksum.hexdigest()
        (artifacts / (name + ".sha256")).write_text(f"{digest}  {name}\n", encoding="ascii")
        recipe = artifacts / "Casks/homoproxy.rb"
        recipe.write_text(cask(version, url, homepage, digest), encoding="utf-8")
        require(not os.path.lexists(output), "输出目录已被占用")
        artifacts.rename(output)
    return output


def main():
    parser = argparse.ArgumentParser(description="验证已签名和公证的 HomoProxy.app，生成自有 Homebrew Cask 的发布文件。")
    parser.add_argument("--app", required=True, type=Path, help="已装订公证凭证的 HomoProxy.app")
    parser.add_argument("--version", required=True, help="应用的对外版本号")
    parser.add_argument("--team-id", required=True, help="Developer ID 所属团队")
    parser.add_argument("--url", required=True, help="最终 ZIP 的 HTTPS 下载地址")
    parser.add_argument("--homepage", required=True, help="项目的 HTTPS 主页")
    parser.add_argument("--output", required=True, type=Path, help="新建的发布文件目录")
    args = parser.parse_args()
    try:
        path = prepare(args.app, args.version, args.team_id, args.url, args.homepage, args.output)
    except (OSError, ValueError, RuntimeError, plistlib.InvalidFileException, subprocess.TimeoutExpired) as error:
        parser.exit(1, f"无法生成发布文件。{error}\n")
    print(f"ZIP、校验文件和 Cask 已保存至 {path}")


if __name__ == "__main__":
    main()
