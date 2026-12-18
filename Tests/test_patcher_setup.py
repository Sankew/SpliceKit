"""Test the patcher's production setup code using disposable bundles only."""
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
MODELS = ROOT / "Patcher/SpliceKit/Models"
DEPENDENCY = "@rpath/SpliceKit.framework/Versions/A/SpliceKit"


@unittest.skipUnless(sys.platform == "darwin", "macOS app setup")
class PatcherSetupTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory(prefix="Patcher setup ")
        cls.addClassCleanup(temp.cleanup)
        directory = Path(temp.name)
        cls.probe = directory / "probe"
        subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
                        "-module-cache-path", directory / "modules",
                        "-import-objc-header", MODELS / "Patcher-Bridging-Header.h",
                        MODELS / "PatcherSetup.swift", MODELS / "ShellHelpers.swift",
                        ROOT / "Tests/PatcherSetupProbe.swift", "-o", cls.probe], check=True)
        source = directory / "fixture.c"
        source.write_text("int main(void) { return 0; }\n")
        cls.library = directory / "SpliceKit"
        cls.linked = directory / "linked"
        cls.stock = directory / "stock"
        clang = ["xcrun", "clang", "-arch", "arm64", "-arch", "x86_64",
                 "-mmacosx-version-min=14.0", source]
        subprocess.run(clang + ["-dynamiclib", "-install_name", DEPENDENCY, "-o", cls.library], check=True)
        subprocess.run(clang + ["-o", cls.stock], check=True)
        subprocess.run(clang + ["-Wl,-needed_library," + str(cls.library), "-o", cls.linked], check=True)

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="Editor's setup ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def invoke(self, action, *args, success=True):
        result = subprocess.run([self.probe, action, self.root, *args],
                                capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0 if success else 1, result.stdout + result.stderr)
        return result.stdout.strip()

    def bundle(self, binary, identifier="com.apple.FinalCut"):
        executable = self.root / "Contents/MacOS/Final Cut Pro"
        executable.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(binary, executable)
        info = {"CFBundleIdentifier": identifier, "CFBundleExecutable": "Final Cut Pro",
                "CFBundleName": "Final Cut Pro", "CFBundleShortVersionString": "13.0"}
        (self.root / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        return executable

    def test_both_editions_and_lookalike(self):
        self.bundle(self.stock)
        self.assertEqual(self.invoke("inspect"), "true stock")
        self.bundle(self.linked, "com.apple.FinalCutApp")
        self.assertEqual(self.invoke("inspect"), "true installed")
        self.bundle(self.stock, "other.example")
        self.assertEqual(self.invoke("inspect"), "false stock")

    def test_invalid_and_partially_linked_copies(self):
        self.bundle(self.stock).write_bytes(b"invalid")
        self.assertIn("invalid", self.invoke("inspect"))
        arm = self.root / "arm"
        intel = self.root / "intel"
        subprocess.run(["xcrun", "lipo", self.linked, "-thin", "arm64", "-output", arm], check=True)
        subprocess.run(["xcrun", "lipo", self.stock, "-thin", "x86_64", "-output", intel], check=True)
        subprocess.run(["xcrun", "lipo", "-create", arm, intel, "-output",
                        self.root / "Contents/MacOS/Final Cut Pro"], check=True)
        self.assertIn("invalid", self.invoke("inspect"))

    def test_bundled_helper_never_needs_developer_tools(self):
        tools = self.root / "tools"
        tools.mkdir()
        shutil.copy2(self.stock, tools / "insert_dylib")
        self.assertTrue(self.invoke("helper", "1").endswith("/tools/insert_dylib"))

    def test_missing_broken_and_retry_after_installation(self):
        self.assertIn("Command Line Tools", self.invoke("helper", "1", success=False))
        self.assertIn("Locations", self.invoke("helper", "2", success=False))
        self.assertIn("fixture download failed", self.invoke("helper", "0", success=False))

    def test_request_is_only_a_request(self):
        self.assertIn("Installation requested", self.invoke("request", "0"))
        self.assertIn("couldn’t start", self.invoke("request", "1"))
        self.assertIn("Command Line Tools", self.invoke("helper", "1", success=False))
