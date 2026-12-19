"""Offline fixtures only. Never inspect installed applications or services."""

from __future__ import annotations

import hashlib
import importlib.util
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest import mock
import zipfile

spec = importlib.util.spec_from_file_location("release", Path(__file__).with_name("release.py"))
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)
original_command = release.command
# RFC 2606 reserved test host. The production CLI explicitly rejects this URL.
fixture_site = "https://cask.invalid/"
fixture_zip = fixture_site + "HomoProxy-1.2.3-arm64.zip"


def write_plist(path, **values):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(plistlib.dumps(values))


def dummy(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b"This is a non-runnable, unsigned release fixture.")
    path.chmod(0o755)


# Run the DSL twice with a synthetic service status. No brew, platform checks,
# file-existence predicates or Cask 'run' commands are invoked.
RUBY_DSL = r"""
class Fixture
  def initialize(active)
    @active = active
    @guards = {}
    @checks = {}
  end
  def cask(name)
    raise unless name == "homoproxy"
    yield
    raise unless @guards.keys.sort == [:install, :uninstall]
    raise unless @checks == {arch: :arm64, macos: :tahoe}
    @guards.each_value do |guard|
      @events = []
      guard.call
      expected = @active ? ["/usr/bin/printf", "/usr/bin/false"] : []
      raise unless @events == expected
    end
  end
  def depends_on(**values); @checks.merge!(values); end
  def version(s); raise unless s == "1.2.3"; end
  def sha256(s); raise unless s.match?(/\A[a-f0-9]{64}\z/); end
  def url(s); raise unless s == ARGV[1]; end
  def name(s); raise unless s == "HomoProxy"; end
  def homepage(s); raise unless s == ARGV[2]; end
  def desc(s); raise if s.empty?; end
  def app(s); raise unless s == "HomoProxy.app"; end
  def preflight_steps(&guard); @guards[:install] = guard; end
  def uninstall_preflight_steps(&guard); @guards[:uninstall] = guard; end
  def if_path_exists(path)
    raise unless path == "/var/run/dev.shisheng.homoproxy.gateway.sock"
    yield if @active
  end
  def run(path, **options)
    raise if options[:sudo] || options[:must_succeed] == false
    @events << path
  end
  def caveats(s); raise unless s.include?("移除后台服务"); end
end
source = File.read(ARGV[0], encoding: "UTF-8")
[false, true].each { |active| Fixture.new(active).instance_eval(source) }
"""


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="HomoProxy Cask checks ")
        self.addCleanup(directory.cleanup)
        self.tmp = Path(directory.name)
        self.app = self.tmp / release.APP
        self.dest = self.tmp / "release"
        self.ext = self.app / "Contents/Library/SystemExtensions" / (release.EXTENSION_ID + ".systemextension")
        self.daemon = self.app / "Contents/MacOS/homoproxyd"
        self.launch = self.app / "Contents/Library/LaunchDaemons" / (release.SERVICE_ID + ".plist")
        for bundle, name, ident, typ in ((self.app, "HomoProxy", release.APP_ID, "APPL"),
                                          (self.ext, release.EXTENSION_ID, release.EXTENSION_ID, "SYSX")):
            dummy(bundle / "Contents/MacOS" / name)
            write_plist(bundle / "Contents/Info.plist", CFBundleIdentifier=ident,
                        CFBundleExecutable=name, CFBundlePackageType=typ, CFBundleVersion="34",
                        CFBundleShortVersionString="1.2.3", LSMinimumSystemVersion="26.0")
        dummy(self.daemon)
        write_plist(self.launch, Label=release.SERVICE_ID, BundleProgram="Contents/MacOS/homoproxyd",
                    ProgramArguments=["homoproxyd", "--serve"], AssociatedBundleIdentifiers=[release.APP_ID])
        self.calls = []
        self.fail_step = None
        self.minimum = "26.0"
        self.debug = False
        self.entitled = True
        self.args = dict(app=self.app, version="1.2.3", team="TEAM123456",
                         url=fixture_zip, homepage=fixture_site, output=self.dest)
        patcher = mock.patch.object(release, "command", side_effect=self.fake_check)
        patcher.start()
        self.addCleanup(patcher.stop)

    def fake_check(self, *args):
        args = tuple(map(os.fspath, args))
        self.calls.append(args)
        # Actual archive and extraction on synthetic regular files; no code runs.
        if args[0] == "/usr/bin/ditto":
            return original_command(*args)
        if self.fail_step in args:
            raise release.ReleaseError("simulated rejection")
        if args[0] == "/usr/bin/lipo":
            self.assertEqual(args[2:], ("-verify_arch", "arm64"))
            self.assertTrue(Path(args[1]).is_file())
        elif args[1] == "vtool":
            self.assertEqual(args[2:5], ("-arch", "arm64", "-show-build"))
            return f"Load command 1\n platform MACOS\n minos {self.minimum}\n sdk 27.3\n".encode()
        elif args[0] == "/usr/bin/codesign":
            if "--display" in args:
                if args[-1].endswith("homoproxyd"):
                    return b""
                return plistlib.dumps({
                    "com.apple.security.get-task-allow": self.debug,
                    "com.apple.developer.system-extension.install": True,
                    "com.apple.developer.networking.networkextension":
                        [release.TUNNEL_ENTITLEMENT] if self.entitled else [],
                    "com.apple.security.app-sandbox": True,
                    "com.apple.security.network.client": True,
                })
            self.assertIn("--verify", args)
            self.assertIn("--strict", args)
            if "--deep" not in args:
                self.assertIn('certificate leaf[subject.OU] = "TEAM123456"', args[-2])
                self.assertIn("1.2.840.113635.100.6.1.13", args[-2])
        elif args[1] == "stapler":
            self.assertEqual(args[2], "validate")
        else:
            self.assertEqual(args[:2], ("/usr/bin/syspolicy_check", "distribution"))
        return b""

    def generate_fixture(self, **changes):
        # Only this isolated test can use a reserved host. There is no
        # production flag for accepting test URLs or unsigned bundles.
        with mock.patch.object(release, "public_host", side_effect=lambda host: host == "cask.invalid"):
            return release.prepare(**{**self.args, **changes})

    def test_archive_checksums_and_both_cask_guards(self):
        dest = self.generate_fixture()
        archive = dest / fixture_zip.split("/")[-1]
        with zipfile.ZipFile(archive) as z:
            self.assertIsNone(z.testzip())
            for item in (self.daemon, self.launch, self.ext / "Contents/Info.plist"):
                self.assertEqual(z.read(str(item.relative_to(self.tmp))), item.read_bytes())
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        self.assertEqual(Path(str(archive) + ".sha256").read_text(), f"{digest}  {archive.name}\n")
        recipe = dest / "Casks/homoproxy.rb"
        text = recipe.read_text()
        self.assertIn(f'sha256 "{digest}"', text)
        self.assertNotIn("terminate_process", text)
        self.assertNotIn("launchctl", text)
        self.assertNotIn("zap ", text)
        self.assertEqual(sum("stapler" in a for a in self.calls), 2)
        self.assertEqual(sum("distribution" in a for a in self.calls), 2)
        self.assertEqual(sum("--test-requirement" in a for a in self.calls), 6)
        for options in (["-c", str(recipe)], ["-e", RUBY_DSL, str(recipe), fixture_zip, fixture_site]):
            subprocess.run(["/usr/bin/ruby", "--disable-gems", *options], check=True,
                           env={"PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"},
                           stdout=subprocess.PIPE, timeout=15)

    def test_placeholder_urls_never_pass_production_validation(self):
        for value in (fixture_zip, "https://example.com/HomoProxy.zip", "http://cask.invalid/a.zip",
                      "file:///secret", "https://127.0.0.1/a.zip", "https://192.168.2.1/file.zip"):
            with self.subTest(value=value), self.assertRaises(release.ReleaseError):
                release.https(value)
        with self.assertRaises(release.ReleaseError):
            release.prepare(**self.args)
        self.assertFalse(self.calls)

    def test_invalid_inputs_and_ruby_interpolation(self):
        for changes in (
            {"url": fixture_zip + "?token=value"}, {"url": fixture_zip + "#{malicious}"},
            {"url": "https://user:password@cask.invalid/file.zip"}, {"url": fixture_site + "../archive.zip"},
            {"url": fixture_zip + "\n"}, {"url": fixture_zip + ".pkg"}, {"homepage": "http://cask.invalid/"},
            {"version": "1.2.3\"\n"}, {"team": "X"}, {"output": self.tmp}, {"output": self.app / "release"},
        ):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                self.generate_fixture(**changes)
        self.assertFalse(self.calls)
        self.assertFalse(self.dest.exists())

    def test_signing_and_notary_failures_never_generate_a_cask(self):
        for fail in ("-verify_arch", "--test-requirement", "--deep", "stapler", "distribution"):
            self.fail_step = fail
            with self.subTest(fail=fail), self.assertRaises(release.ReleaseError):
                self.generate_fixture()
            self.assertFalse(self.dest.exists())
        self.fail_step = None
        self.debug = True
        with self.assertRaises(release.ReleaseError):
            self.generate_fixture()
        self.debug, self.entitled = False, False
        with self.assertRaises(release.ReleaseError):
            self.generate_fixture()

    def test_versions_arch_and_nested_bundles(self):
        with self.assertRaises(release.ReleaseError):
            self.generate_fixture(version="1.2.4")
        self.minimum = "27.0"
        with self.assertRaises(release.ReleaseError):
            self.generate_fixture()
        self.minimum = "26.0"
        self.daemon.chmod(0o644)
        with self.assertRaises(release.ReleaseError):
            self.generate_fixture()
        self.daemon.chmod(0o755)
        self.launch.write_bytes(plistlib.dumps({"Label": "different"}))
        with self.assertRaises(release.ReleaseError):
            self.generate_fixture()
        self.assertFalse(self.dest.exists())

    def test_rejects_external_link_and_existing_release(self):
        (self.app / "outside").symlink_to(self.tmp)
        with self.assertRaises(release.ReleaseError):
            self.generate_fixture()
        self.dest.mkdir()
        (self.dest / "keep").write_text("unchanged")
        with self.assertRaises(release.ReleaseError):
            self.generate_fixture()
        self.assertEqual((self.dest / "keep").read_text(), "unchanged")

    def test_invalid_after_unzip_keeps_release_private(self):
        def reject_extracted(*args):
            if args[0] == "/usr/bin/syspolicy_check" and Path(args[-1]) != self.app:
                raise release.ReleaseError("unpacked ticket mismatch")
            return self.fake_check(*args)

        with mock.patch.object(release, "command", side_effect=reject_extracted):
            with self.assertRaises(release.ReleaseError):
                self.generate_fixture()
        self.assertFalse(self.dest.exists())
        self.assertEqual(list(self.tmp.iterdir()), [self.app])


if __name__ == "__main__":
    unittest.main()
