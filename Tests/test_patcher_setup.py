"""Test the patcher's production setup code using disposable bundles only."""
from contextlib import ExitStack, contextmanager
import hashlib
import json
import os
from pathlib import Path
import plistlib
import select
import shutil
import subprocess
import sys
import tempfile
import time
import unicodedata
import unittest

if __package__:
    from . import publisher_witness
else:
    import publisher_witness


ROOT = Path(__file__).resolve().parents[1]
MODELS = ROOT / "Patcher/SpliceKit/Models"
DEPENDENCY = "@rpath/SpliceKit.framework/Versions/A/SpliceKit"


class PatcherSourceBoundaries(unittest.TestCase):
    """Check code outside the disposable probe without loading an editor or touching cfprefsd."""

    def test_patcher_does_not_target_original_editor_preferences(self):
        for source in (ROOT / "Patcher/SpliceKit").rglob("*.swift"):
            with self.subTest(source=source.name):
                text = source.read_text()
                self.assertNotIn("CloudContentFirstLaunchCompleted", text)
                self.assertNotIn("FFCloudContentDisabled", text)
                self.assertNotRegex(text, r"CFPreferences(?:Set|AppSynchronize)|UserDefaults\(\s*suiteName:")

    def test_runtime_cloud_preferences_are_read_only(self):
        runtime = (ROOT / "Sources/SpliceKit.m").read_text()
        for key in ("CloudContentFirstLaunchCompleted", "FFCloudContentDisabled"):
            for line in runtime.splitlines():
                if key in line:
                    self.assertIn(f'boolForKey:@"{key}"', line)

    def test_ducking_guide_names_both_matching_bundled_files_before_launch(self):
        panel = (ROOT / "Patcher/SpliceKit/Views/StatusPanel.swift").read_text()
        for relative in ("examples/audio_ducking_4_1.lua", "lib/skducking_4_1.lua"):
            self.assertIn(relative, panel)
            self.assertTrue((ROOT / "Lua Scripts" / relative).is_file())
        self.assertIn("Back up", panel)
        self.assertIn("out of auto", panel)
        model = (MODELS / "PatcherModel.swift").read_text()
        gate = model.index("LuaLaunchReview.required")
        self.assertLess(model.index("try lock.checkAccess(to: appURL"), gate)
        self.assertLess(gate, model.index("NSWorkspace.shared.openApplication(at:"))


@unittest.skipUnless(sys.platform == "darwin", "macOS app setup")
class PatcherSetupTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory(prefix="Patcher setup ")
        cls.addClassCleanup(temp.cleanup)
        directory = Path(temp.name)
        cls.probe = directory / "probe"
        subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
                        "-module-cache-path", ROOT / "build/ModuleCache",
                        "-import-objc-header", MODELS / "Patcher-Bridging-Header.h",
                        MODELS / "PatcherSetup.swift", MODELS / "ShellHelpers.swift",
                        MODELS / "PatchInstallation.swift", MODELS / "PatchRecovery.swift", MODELS / "PatchContents.swift",
                        ROOT / "Tests/PatcherSetupProbe.swift", "-o", cls.probe], check=True)
        source = directory / "fixture.c"
        source.write_text(r"""
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
    if ((argc == 2 || argc == 4) && strcmp(argv[1], "--consumer-fixture") == 0) {
        puts("ready");
        fflush(stdout);
        char line[32];
        if (!fgets(line, sizeof line, stdin) || strcmp(line, "resume\n") != 0) return 1;
        if (argc == 4) {
            // Only open the resource after the publisher has already returned.
            FILE *resource = fopen(argv[2], "r");
            if (!resource || !fgets(line, sizeof line, resource)) return 2;
            fclose(resource);
            if (strcmp(line, argv[3])) return 3;
        }
    }
    return 0;
}
""")
        cls.library = directory / "SpliceKit"
        cls.linked = directory / "linked"
        cls.stock = directory / "stock"
        clang = ["xcrun", "clang", "-arch", "arm64", "-arch", "x86_64",
                 "-mmacosx-version-min=14.0", source]
        subprocess.run(clang + ["-dynamiclib", "-install_name", DEPENDENCY, "-o", cls.library], check=True)
        subprocess.run(clang + ["-o", cls.stock], check=True)
        subprocess.run(clang + ["-Wl,-needed_library," + str(cls.library),
                                "-Wl,-rpath,@executable_path/../Frameworks", "-o", cls.linked], check=True)

    def setUp(self):
        # Move just the disposable home between filesystems. Keep the compiled
        # probe, fixture binaries and module cache under the original TMPDIR.
        temp = publisher_witness.fixture_directory(publisher_witness.SETUP, "Editor's setup ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).absolute()

    def invoke(self, action, *args, success=True, timeout=20):
        result = subprocess.run([self.probe, action, self.root, *args],
                                env={**os.environ, "HOME": str(self.root)}, capture_output=True, text=True, timeout=timeout)
        self.assertEqual(result.returncode, 0 if success else 1, result.stdout + result.stderr)
        return result.stdout.strip()

    def deployment_command(self, action, *args):
        self.assertTrue((ROOT / "Scripts/deploy.py").is_file(), "Run with the integrated developer deployment helper")
        return [sys.executable, "-B", ROOT / "Tests/PatcherDeploymentProbe.py", action, self.destination.parent, *args]

    def deployment(self, action="check", *args, refused=False):
        result = subprocess.run(self.deployment_command(action, *args), env={**os.environ, "HOME": str(self.root)},
                                capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 1 if refused else 0, result.stdout + result.stderr)
        if refused:
            self.assertTrue(result.stdout.startswith("refused "), result.stdout + result.stderr)
        return result.stdout.strip()

    @contextmanager
    def paused(self, command, error=None, *, witness=None):
        # Both probes signal only when the requested production boundary is reached.
        messages = []
        with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env={**os.environ, "HOME": str(self.root)}, text=True) as child:
            try:
                deadline = time.monotonic() + 20
                while True:
                    ready, _, _ = select.select([child.stdout], [], [], max(0, deadline - time.monotonic()))
                    self.assertTrue(ready, f"No readiness signal from {command}")
                    line = child.stdout.readline()
                    if witness is None:
                        self.assertEqual(line, "ready\n", command)
                        break
                    # Each syscall waits for a reply. Stop on the actual
                    # promotion, with the original still in recovery.
                    self.assertTrue(line.startswith("["), f"No native promotion observed for {command}: {line}")
                    if witness.record(*json.loads(line)):
                        break
                    child.stdin.write("resume\n")
                    child.stdin.flush()
                yield messages
            finally:
                try:
                    out, err = child.communicate("resume\n", timeout=20)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.communicate()
                    raise
            self.assertEqual(child.returncode, 1 if error else 0, out + err)
            messages.append(out + err)
            if error:
                self.assertIn(error, out + err)

    def snapshot(self):
        """Include hidden files, directory entries, symlink targets and identities."""
        result = {}
        for item in self.root.rglob("*"):
            info = item.lstat()
            content = None
            if item.is_symlink():
                content = os.readlink(item)
            elif item.is_file():
                content = hashlib.sha256(item.read_bytes()).hexdigest()
            result[item.relative_to(self.root)] = (info.st_dev, info.st_ino, info.st_mode, info.st_mtime_ns, content)
        return result

    def interrupt(self, operation, target):
        result = subprocess.run([self.probe, operation, self.root, "interrupt-" + target],
                                env={**os.environ, "HOME": str(self.root)}, capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 86, result.stdout + result.stderr)
        self.assertEqual(self.invoke("pending"), "true")

    def bundle(self, binary, identifier="com.apple.FinalCut"):
        executable = self.root / "Contents/MacOS/Final Cut Pro"
        executable.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(binary, executable)
        info = {"CFBundleIdentifier": identifier, "CFBundleExecutable": "Final Cut Pro",
                "CFBundleName": "Final Cut Pro", "CFBundleShortVersionString": "13.0"}
        (self.root / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        return executable

    def fixture(self):
        self.bundle(self.stock)
        self.original = self.root / "Original/FCP.app"
        self.destination = self.root / "Applications/SpliceKit/FCP.app"
        self.payload = self.root / "payload"
        (self.original / "Contents").parent.mkdir(parents=True)
        (self.root / "Contents").rename(self.original / "Contents")
        (self.original / "Contents/Frameworks").mkdir()
        (self.original / "Contents/Resources").mkdir()
        (self.original / "Contents/Resources/fixture.txt").write_text("original")
        (self.payload / "tools").mkdir(parents=True)
        (self.payload / "Scripts/lua").mkdir(parents=True)
        (self.payload / "Scripts/lua/example.lua").write_text("example")
        (self.payload / "Lua-LICENSE.txt").write_text("license fixture")
        (self.payload / "RolesBasedMixer/manual").mkdir(parents=True)
        (self.payload / "RolesBasedMixer/LICENSE").write_text("mixer license")
        (self.payload / "RolesBasedMixer/manual/index.html").write_text("mixer help")
        (self.payload / "RolesBasedMixer/manual/hardware.html").write_text("hardware guide")
        shutil.copy2(ROOT / "Patcher/SpliceKit/Resources/entitlements.plist", self.payload)
        shutil.copy2(self.library, self.payload / "SpliceKit")
        shutil.copy2(self.linked, self.root / "linked")
        for name in ("insert_dylib", "beat-detector", "silence-detector", "structure-analyzer",
                     "SpliceKitMixer", "parakeet-transcriber", "whisper-transcriber"):
            shutil.copy2(self.stock, self.payload / "tools" / name)

    def test_opening_goes_straight_to_a_ready_copy_and_stops_for_decisions(self):
        self.fixture()
        self.invoke("install", "ok")
        self.assertEqual(self.invoke("startup").splitlines(), [
            "launch activate updateThenLaunch showWindow showWindow showWindow showWindow showWindow showWindow",
            "showWindow"])

    def test_install_then_update_without_helper_or_developer_tools(self):
        self.fixture()
        self.invoke("install", "ok")
        self.assertEqual((self.original / "Contents/MacOS/Final Cut Pro").read_bytes(), self.stock.read_bytes())
        scripts = self.root / "Library/Application Support/SpliceKit/lua"
        self.assertEqual((scripts / "example.lua").read_text(), "example")
        (scripts / "example.lua").write_text("custom")
        preserved = {"examples/audio_ducking.lua": "personal settings", "lib/skutil.lua": "personal helper"}
        incoming = ("examples/audio_ducking_4_1.lua", "lib/skducking_4_1.lua")
        for relative, contents in preserved.items():
            (scripts / relative).parent.mkdir(exist_ok=True)
            (scripts / relative).write_text(contents)
        for relative in (*preserved, *incoming):
            target = self.payload / "Scripts/lua" / relative
            target.parent.mkdir(exist_ok=True)
            shutil.copy2(ROOT / "Lua Scripts" / relative, target)
        tools = self.destination.parent / "tools"
        (tools / "ffmpeg").write_text("custom")
        other = self.destination.parent / "Other.app"
        other.mkdir()
        (self.payload / "tools/insert_dylib").unlink()
        self.original.rename(self.root / "Moved.app")
        if publisher_witness.FILESYSTEM in os.environ:
            (tools / "beat-detector").write_bytes(publisher_witness.PRIOR)
            witness = publisher_witness.PublisherWitness(self, "patcher", self.root, self.stock.read_bytes())
            with self.paused([self.probe, "update", self.root, "hold-native-publisher"], witness=witness):
                witness.report()
            witness.check_result()
        else:
            self.invoke("update", "ok")
        self.assertTrue(other.is_dir())
        self.assertEqual((scripts / "example.lua").read_text(), "custom")
        for relative, contents in preserved.items():
            self.assertEqual((scripts / relative).read_text(), contents)
        for relative in incoming:
            self.assertEqual((scripts / relative).read_bytes(), (ROOT / "Lua Scripts" / relative).read_bytes())
        self.assertEqual((tools / "ffmpeg").read_text(), "custom")
        framework = self.destination / "Contents/Frameworks/SpliceKit.framework"
        self.assertEqual((framework / "Resources/Lua-LICENSE.txt").read_text(), "license fixture")
        self.assertEqual((framework / "Resources/RolesBasedMixer/LICENSE").read_text(), "mixer license")
        self.assertEqual((framework / "Resources/RolesBasedMixer/manual/index.html").read_text(), "mixer help")
        self.assertEqual((framework / "Resources/RolesBasedMixer/manual/hardware.html").read_text(), "hardware guide")
        info = plistlib.loads((framework / "Resources/Info.plist").read_bytes())
        self.assertEqual((info["CFBundleShortVersionString"], info["CFBundleVersion"]), ("1.2.3", "7"))
        subprocess.run(["/usr/bin/codesign", "--verify", self.destination], check=True)

    def test_failed_and_cancelled_rebuilds_preserve_copy_and_tools(self):
        self.fixture()
        self.invoke("install", "ok")
        existing = self.destination / "Contents/Resources/fixture.txt"
        (self.original / "Contents/Resources/fixture.txt").write_text("new")
        tool = self.destination.parent / "tools/beat-detector"
        tool.write_text("old tool")
        for reason in ("invalid", "cancel", "unchanged", "running"):
            with self.subTest(reason=reason):
                self.invoke("rebuild", reason, success=False)
                self.assertEqual(existing.read_text(), "original")
                self.assertEqual(tool.read_text(), "old tool")
                self.assertFalse(list(self.destination.parent.glob(".SpliceKit-*")))
        self.invoke("rebuild", "ok")
        self.assertEqual(existing.read_text(), "new")

    def test_update_validates_an_actual_signature_and_entitlements(self):
        self.fixture()
        self.invoke("install", "ok")
        old = self.destination / "Contents/MacOS/Final Cut Pro"
        contents = old.read_bytes()
        self.assertIn("invalid signature", self.invoke("update", "invalid", success=False))
        (self.payload / "entitlements.plist").write_bytes(plistlib.dumps({"test-only": True}))
        self.assertIn("entitlement", self.invoke("update", "ok", success=False))
        self.assertEqual(old.read_bytes(), contents)

    def test_unavailable_setup_prerequisites_do_not_discard_an_installation(self):
        self.fixture()
        self.invoke("install", "ok")
        (self.payload / "tools/insert_dylib").unlink()
        self.assertIn("Command Line Tools", self.invoke("rebuild", "missing", success=False))
        self.assertTrue(self.destination.is_dir())
        (self.payload / "tools/SpliceKitMixer").unlink()
        self.assertIn("SpliceKitMixer", self.invoke("update", "ok", success=False))
        self.assertTrue(self.destination.is_dir())

    def test_refuse_unrelated_existing_destination(self):
        self.fixture()
        self.destination.mkdir(parents=True)
        (self.destination / "personal").write_text("keep")
        for operation in ("install", "rebuild", "update"):
            self.invoke(operation, "ok", success=False)
            self.assertEqual((self.destination / "personal").read_text(), "keep")

    def change_plist(self, app, **changes):
        path = app / "Contents/Info.plist"
        info = plistlib.loads(path.read_bytes())
        info.update(changes)
        path.write_bytes(plistlib.dumps(info))

    def check_edition_collision(self, original_id, other_id):
        self.fixture()
        self.change_plist(self.original, CFBundleIdentifier=original_id)
        self.invoke("install", "ok")
        self.assertEqual(self.invoke("selection"), original_id)
        self.assertEqual(self.invoke("access"), original_id)
        previous = self.destination.stat().st_ino
        for version in ("13.0", "14.0"):
            self.change_plist(self.original, CFBundleIdentifier=other_id, CFBundleShortVersionString=version)
            self.assertEqual(self.invoke("status"), "notInstalled false false false")
            for action in ("selection", "access", "update", "rebuild"):
                with self.subTest(version=version, action=action):
                    self.assertIn("different Final Cut Pro edition", self.invoke(action, "ok", success=False))
                    self.assertEqual(self.destination.stat().st_ino, previous)
        self.original.rename(self.root / "Offline.app")
        (self.payload / "tools/insert_dylib").unlink()
        self.invoke("update", "ok")
        self.assertEqual(self.invoke("selection"), original_id)
        self.assertEqual(self.invoke("access"), original_id)

    def test_creator_original_cannot_replace_or_select_standard_copy(self):
        self.check_edition_collision("com.apple.FinalCut", "com.apple.FinalCutApp")

    def test_standard_original_cannot_replace_or_select_creator_copy(self):
        self.check_edition_collision("com.apple.FinalCutApp", "com.apple.FinalCut")

    def test_launch_gate_never_defaults_a_missing_or_wrong_edition_to_standard(self):
        self.fixture()
        self.invoke("install", "ok")
        for app in (self.destination, self.original):
            plist = app / "Contents/Info.plist"
            data = plist.read_bytes()
            for identifier in (None, "other.example", "com.apple.FinalCutApp"):
                with self.subTest(app=app, identifier=identifier):
                    info = plistlib.loads(data)
                    if identifier is None:
                        del info["CFBundleIdentifier"]
                    else:
                        info["CFBundleIdentifier"] = identifier
                    plist.write_bytes(plistlib.dumps(info))
                    before = self.snapshot()
                    self.assertEqual(self.invoke("status"), "notInstalled false false false")
                    self.invoke("access", success=False)
                    self.assertEqual(self.snapshot(), before)
            plist.write_bytes(data)
            self.assertEqual(self.invoke("access"), "com.apple.FinalCut")

    def test_new_install_and_manual_examples_do_not_prompt_for_automatic_scripts(self):
        self.fixture()
        self.invoke("install", "ok")
        lua = self.root / "Library/Application Support/SpliceKit/lua"
        self.assertEqual(self.invoke("lua-review"), "clear")
        (lua / "examples").mkdir()
        (lua / "examples/audio_ducking.lua").write_text("custom manual script")
        (lua / "auto/readme.txt").write_text("nothing to execute")
        before = self.snapshot()
        self.assertEqual(self.invoke("lua-review"), "clear")
        self.assertEqual(self.snapshot(), before)

    def test_renamed_startup_script_requires_review_after_offline_update_and_keeps_custom_pair(self):
        self.fixture()
        self.invoke("install", "ok")
        self.original.rename(self.root / "Disconnected.app")
        (self.payload / "tools/insert_dylib").unlink()
        lua = self.root / "Library/Application Support/SpliceKit/lua"
        custom = {"auto/my mix.lua": b'require("old_ducking")', "examples/audio_ducking_4_1.lua": b"custom entry",
                  "lib/skducking_4_1.lua": b"custom helper"}
        for name, data in custom.items():
            path = lua / name
            path.parent.mkdir(exist_ok=True)
            path.write_bytes(data)
            if not name.startswith("auto/"):
                bundled = self.payload / "Scripts/lua" / name
                bundled.parent.mkdir(exist_ok=True)
                shutil.copy2(ROOT / "Lua Scripts" / name, bundled)
        self.invoke("update", "missing")
        before = self.snapshot()
        self.assertEqual(self.invoke("lua-review"), "automatic")
        self.assertEqual(self.snapshot(), before)
        for name, data in custom.items():
            self.assertEqual((lua / name).read_bytes(), data)
        (lua / "auto/my mix.lua").rename(self.root / "backup.lua")
        self.assertEqual(self.invoke("lua-review"), "clear")

    def test_unexpected_auto_folder_requires_review_without_touching_its_target(self):
        self.fixture()
        self.invoke("install", "ok")
        auto = self.root / "Library/Application Support/SpliceKit/lua/auto"
        auto.rmdir()
        auto.symlink_to(self.root / "unmounted", target_is_directory=True)
        before = self.snapshot()
        self.assertEqual(self.invoke("lua-review"), "unavailable")
        self.assertEqual(self.snapshot(), before)
        auto.unlink()
        self.assertEqual(self.invoke("lua-review"), "clear")

    def test_newer_original_leaves_existing_editor_update_available_without_tools(self):
        self.fixture()
        self.invoke("install", "ok")
        self.assertEqual(self.invoke("status"), "current true false false")
        self.change_plist(self.original, CFBundleVersion="2")
        self.assertEqual(self.invoke("status"), "fcpUpdateAvailable true true false")
        framework = self.destination / "Contents/Frameworks/SpliceKit.framework"
        info = framework / "Versions/A/Resources/Info.plist"
        values = plistlib.loads(info.read_bytes())
        values["CFBundleVersion"] = "6"
        info.write_bytes(plistlib.dumps(values))
        self.assertEqual(self.invoke("status"), "updateAvailable false true false")
        (self.payload / "tools/insert_dylib").unlink()
        self.invoke("update", "missing")
        self.assertEqual(self.invoke("status"), "fcpUpdateAvailable true true false")
        self.assertNotIn("CFBundleVersion", plistlib.loads((self.destination / "Contents/Info.plist").read_bytes()))

    def test_missing_or_thin_framework_blocks_launch_even_with_new_stock(self):
        self.fixture()
        self.invoke("install", "ok")
        self.change_plist(self.original, CFBundleShortVersionString="14.0")
        (self.payload / "tools/insert_dylib").unlink()
        binary = self.destination / "Contents/Frameworks/SpliceKit.framework/Versions/A/SpliceKit"
        binary.unlink()
        self.assertEqual(self.invoke("status"), "updateAvailable false true true")
        for arch in ("arm64", "x86_64"):
            binary.unlink(missing_ok=True)
            subprocess.run(["xcrun", "lipo", self.library, "-thin", arch, "-output", binary], check=True)
            self.assertEqual(self.invoke("status"), "updateAvailable false true true")
        self.invoke("update", "missing")
        self.assertEqual(self.invoke("status"), "fcpUpdateAvailable true true false")
        info = plistlib.loads((self.destination / "Contents/Info.plist").read_bytes())
        self.assertEqual(info["CFBundleShortVersionString"], "13.0")

    def test_same_edition_replaced_after_confirmation_is_preserved(self):
        self.fixture()
        self.invoke("install", "ok")
        self.assertIn("copy changed", self.invoke("changed-after-confirmation", success=False))
        self.assertTrue(self.destination.is_dir())
        self.assertTrue((self.root / "Prior.app").is_dir())

    def test_destination_exchanged_during_publication_rolls_back_tools(self):
        self.fixture()
        self.invoke("install", "ok")
        tool = self.destination.parent / "tools/silence-detector"
        tool.write_text("old")
        self.assertIn("copy changed", self.invoke("update", "changed-before-app", success=False))
        self.assertEqual(tool.read_text(), "old")
        self.assertTrue(self.destination.is_dir())
        self.assertTrue((self.root / "Prior.app").is_dir())
        # The rollback must not discard the staged app when the confirmed
        # public directory no longer matches the one selected for the update.
        self.assertEqual(self.invoke("pending"), "true")
        replacement, = self.destination.parent.glob(".SpliceKit-*/FCP.app")
        self.invoke("update", "ok")
        self.assertTrue(replacement.is_dir())
        self.assertEqual(self.invoke("pending"), "false")

    def test_too_new_source_stops_before_copy(self):
        self.fixture()
        plist = self.original / "Contents/Info.plist"
        info = plistlib.loads(plist.read_bytes())
        info["LSMinimumSystemVersion"] = "99.0"
        plist.write_bytes(plistlib.dumps(info))
        self.assertIn("99.0", self.invoke("install", "ok", success=False))
        self.assertFalse(self.destination.exists())

    def test_revert_published_item_if_next_rename_fails(self):
        (self.root / "old").write_text("old")
        message = self.invoke("rollback", success=False)
        self.assertIn("second", message)
        self.assertIn("preserved", message)
        self.assertEqual((self.root / "old").read_text(), "old")

    def test_interrupted_first_install_resumes_and_preserves_custom_script(self):
        self.fixture()
        self.interrupt("install", "example.lua")
        self.assertFalse(self.destination.exists())
        script = self.root / "Library/Application Support/SpliceKit/lua/example.lua"
        script.write_text("my changes")
        self.invoke("install", "ok")
        self.assertEqual(self.invoke("pending"), "false")
        self.assertEqual(script.read_text(), "my changes")

    def test_detect_each_interrupted_swap_even_with_current_app_version(self):
        self.fixture()
        self.invoke("install", "ok")
        tools = self.destination.parent / "tools"
        (tools / "personal").write_text("keep")
        (self.payload / "tools/Tokenizer.bundle").mkdir()
        (self.payload / "tools/insert_dylib").unlink()
        self.original.rename(self.root / "Moved.app")
        for name in ("silence-detector", "structure-analyzer", "beat-detector", "SpliceKitMixer",
                     "parakeet-transcriber", "whisper-transcriber", "Tokenizer.bundle", "FCP.app"):
            with self.subTest(after=name):
                (tools / "beat-detector").write_text("old")
                self.interrupt("update", name)
                self.invoke("update", "ok")
                self.assertEqual(self.invoke("pending"), "false")
                self.assertEqual((tools / "beat-detector").read_bytes(), self.stock.read_bytes())
                self.assertEqual((tools / "personal").read_text(), "keep")

    def test_failed_rollback_preserves_data_until_and_after_repair(self):
        self.fixture()
        self.invoke("install", "ok")
        tool = self.destination.parent / "tools/silence-detector"
        tool.write_text("previous version")
        self.assertIn("recovery folder", self.invoke("rebuild", "failed-rollback", success=False))
        self.assertEqual(self.invoke("pending"), "true")
        backup, = self.destination.parent.glob(".SpliceKit-*/silence-detector")
        self.assertEqual(backup.read_text(), "previous version")
        self.invoke("update", "rollback", success=False)
        self.assertEqual(self.invoke("pending"), "true")
        self.invoke("update", "ok")
        self.assertEqual(self.invoke("pending"), "false")
        self.assertEqual(tool.read_bytes(), self.stock.read_bytes())
        self.assertEqual(backup.read_text(), "previous version")

    def test_exclusive_rename_failure_restores_previous_item(self):
        self.fixture()
        self.invoke("install", "ok")
        tool = self.destination.parent / "tools/silence-detector"
        tool.write_text("previous version")
        message = self.invoke("update", "fallback-failure", success=False)
        self.assertIn("silence-detector", message)
        self.assertIn("preserved", message)
        self.assertEqual(tool.read_text(), "previous version")
        self.assertFalse(list(self.destination.parent.glob(".SpliceKit-*")))

    def test_interrupt_between_exclusive_renames_keeps_recovery_data(self):
        self.fixture()
        self.invoke("install", "ok")
        tool = self.destination.parent / "tools/silence-detector"
        tool.write_text("previous version")
        self.interrupt("update", "fallback-silence-detector")
        self.assertFalse(tool.exists())
        backup, = self.destination.parent.glob(".SpliceKit-*/silence-detector")
        self.invoke("update", "ok")
        self.assertEqual(self.invoke("pending"), "false")
        self.assertEqual(tool.read_bytes(), self.stock.read_bytes())
        self.assertEqual(backup.read_text(), "previous version")

        leftovers = set(self.destination.parent.glob(".SpliceKit-*"))
        self.interrupt("update", "fallback-FCP.app")
        self.assertFalse(self.destination.exists())
        recovery, = {item for item in self.destination.parent.glob(".SpliceKit-*")
                     if item.is_dir() and item not in leftovers}
        old = recovery / "FCP.app/Contents/Resources/fixture.txt"
        self.invoke("install", "ok")
        self.assertEqual(self.invoke("pending"), "false")
        self.assertTrue(self.destination.is_dir())
        self.assertEqual(old.read_text(), "original")

    def test_unrecognized_pending_file_is_never_overwritten(self):
        self.fixture()
        self.invoke("install", "ok")
        for name in (".SpliceKit-install-pending", self.invoke("record", "FCP.app"), ".SpliceKit-deploy-pending"):
            marker = self.destination.parent / name
            for dangling in (False, True):
                with self.subTest(name=name, dangling=dangling):
                    if dangling:
                        marker.symlink_to(self.root / "missing")
                    else:
                        marker.write_text("personal")
                    before = self.snapshot()
                    self.invoke("access", success=False)
                    self.invoke("update", "ok", success=False)
                    self.assertEqual(self.snapshot(), before)
                    marker.unlink()
        self.invoke("access")

    def test_lock_rejects_links_and_directories_without_replacing_or_truncating(self):
        self.fixture()
        self.destination.parent.mkdir(parents=True)
        lock = self.destination.parent / ".splicekit-install.lock"
        personal = self.root / "personal"
        personal.write_text("keep")
        for kind in ("link", "hardlink", "directory"):
            with self.subTest(kind=kind):
                if kind == "link":
                    lock.symlink_to(personal)
                elif kind == "hardlink":
                    os.link(personal, lock)
                else:
                    lock.mkdir()
                before = self.snapshot()
                self.invoke("install", "ok", success=False)
                self.assertEqual(self.snapshot(), before)
                if kind == "directory":
                    lock.rmdir()
                else:
                    lock.unlink()
        lock.write_text("keep")
        identity = lock.stat()
        self.invoke("install", "ok")
        self.invoke("access")
        self.assertTrue(os.path.samestat(identity, lock.stat()))
        self.assertEqual(lock.read_text(), "keep")

    def test_stale_selection_cannot_clear_new_or_replaced_shared_marker(self):
        self.fixture()
        self.invoke("install", "ok")
        original = self.destination.stat()
        marker = self.destination.parent / ".SpliceKit-install-pending"
        for phase in ("hold-selection", "hold-publish"):
            with self.paused([self.probe, "update", self.root, phase], "pending installation changed"):
                if marker.exists():
                    marker.rename(self.root / "previous marker")
                marker.write_bytes(b"SpliceKit installation pending v1\n")
                saved = marker.stat()
            self.assertTrue(os.path.samestat(original, self.destination.stat()))
            self.assertTrue(os.path.samestat(saved, marker.stat()))
            self.assertIn("Finish repairing", self.invoke("access", success=False))
        self.invoke("update", "ok")
        self.assertFalse(marker.exists())
        self.invoke("access")

    def test_unfinished_developer_deployment_blocks_changes_and_launch_until_resolved(self):
        self.fixture()
        self.invoke("install", "ok")
        original = self.destination.stat()
        pending = self.destination.parent / ".SpliceKit-deploy-pending"
        with self.paused([self.probe, "update", self.root, "hold-publish"], "developer deployment"):
            pending.mkdir()
            (pending / "backup").write_text("keep")
        self.assertTrue(os.path.samestat(original, self.destination.stat()))
        before = self.snapshot()
        for action in ("install", "update", "rebuild", "restore", "access"):
            with self.subTest(action=action):
                self.assertIn("developer deployment", self.invoke(action, "ok", success=False))
        self.assertEqual(self.invoke("status"), "notInstalled false false false")
        self.assertEqual(self.snapshot(), before)
        pending.rename(self.root / "resolved")
        self.invoke("update", "ok")
        self.invoke("access")
        self.assertEqual((self.root / "resolved/backup").read_text(), "keep")

    def test_recheck_running_consumers_and_lock_identity_before_publication(self):
        self.fixture()
        self.invoke("install", "ok")
        original = self.destination.stat()
        tool = self.destination.parent / "tools/beat-detector"
        tool.write_text("old tool")
        running = self.root / "running"
        lock = self.destination.parent / ".splicekit-install.lock"
        with self.paused([self.probe, "update", self.root, "hold-publish"], "copy is running"):
            running.touch()
        running.unlink()
        with self.paused([self.probe, "update", self.root, "hold-publish"], "Can’t verify"):
            lock.rename(self.root / "prior lock")
            lock.write_text("different inode")
        self.assertEqual(lock.read_text(), "different inode")
        self.assertTrue(os.path.samestat(original, self.destination.stat()))
        self.assertEqual(tool.read_text(), "old tool")
        self.assertEqual(self.invoke("pending"), "false")
        self.invoke("update", "ok")
        self.assertEqual(tool.read_bytes(), self.stock.read_bytes())

    def test_real_standalone_companion_blocks_publication_then_offline_retry_succeeds(self):
        self.fixture()
        self.invoke("install", "ok")
        self.original.rename(self.root / "Disconnected.app")
        (self.payload / "tools/insert_dylib").unlink()
        helper = self.destination.parent / "tools/parakeet-transcriber"
        with self.paused([helper, "--consumer-fixture"]):
            before = self.snapshot()
            for action in ("update", "access"):
                self.assertIn("shared SpliceKit tool", self.invoke(action, "consumer", success=False))
            self.assertEqual(self.snapshot(), before)
        self.invoke("update", "consumer")
        self.invoke("access", "consumer")

    def test_embedded_transcriber_blocks_both_publishers_until_offline_retry(self):
        self.fixture()
        self.invoke("install", "ok")
        self.original.rename(self.root / "Disconnected.app")
        (self.payload / "tools/insert_dylib").unlink()
        helper = (self.destination / "Contents/Frameworks/SpliceKit.framework/Versions/A/Resources"
                  / "parakeet-transcriber")
        shutil.copy2(self.stock, helper)
        with self.paused([helper, "--consumer-fixture"]):
            before = self.snapshot()
            self.assertIn("parakeet-transcriber", self.deployment("idle", refused=True))
            for action in ("update", "access"):
                self.assertIn("embedded SpliceKit tool", self.invoke(action, "consumer", success=False))
            self.assertEqual(self.snapshot(), before)
        self.deployment("idle")
        self.invoke("update", "consumer")
        self.invoke("access", "consumer")
        self.assertFalse(helper.exists())

    def test_support_and_cache_helpers_block_both_publishers(self):
        self.fixture()
        self.invoke("install", "ok")
        for folder in ("Library/Application Support", "Library/Caches"):
            helper = self.root / folder / "SpliceKit/tools/whisper-transcriber"
            helper.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(self.stock, helper)
            with self.paused([helper, "--consumer-fixture"]):
                self.assertIn("whisper-transcriber", self.deployment("idle", refused=True))
                self.assertIn("shared SpliceKit tool", self.invoke("update", "consumer", success=False))
        self.deployment("idle")
        self.invoke("update", "consumer")

    def test_moved_enhanced_editor_blocks_setup_but_stock_editor_does_not(self):
        self.fixture()
        executable = "Contents/MacOS/Final Cut Pro"
        with self.paused([self.original / executable, "--consumer-fixture"]):
            self.invoke("install", "consumer")
            self.deployment("idle")
            self.invoke("update", "consumer")
        # Relocate a real linked fixture executable and its mock dylib. This
        # binary has no editor code and only waits for the test pipe.
        moved = self.root / "Elsewhere/Renamed.app"
        shutil.copytree(self.original, moved)
        (moved / executable).unlink()
        shutil.copy2(self.linked, moved / executable)
        library = moved / "Contents/Frameworks/SpliceKit.framework/Versions/A/SpliceKit"
        library.parent.mkdir(parents=True)
        shutil.copy2(self.library, library)
        with self.paused([moved / executable, "--consumer-fixture"]):
            before = self.snapshot()
            self.assertIn("Renamed.app", self.deployment("idle", refused=True))
            self.assertIn("Renamed.app", self.invoke("rebuild", "consumer", success=False))
            self.assertIn("Renamed.app", self.invoke("access", "consumer", success=False))
            self.assertEqual(self.snapshot(), before)
        self.invoke("rebuild", "consumer")

    def check_late_consumer(self, phase):
        self.fixture()
        version = self.payload / "tools/Tokenizer.bundle/version"
        version.parent.mkdir()
        version.write_text("old")
        self.invoke("install", "ok")
        self.original.rename(self.root / "Disconnected.app")
        (self.payload / "tools/insert_dylib").unlink()
        version.write_text("new")
        app = self.destination.stat()
        tools = self.destination.parent / "tools"
        previous = tools / "silence-detector"
        previous.write_text("previous revision")
        second = tools / "structure-analyzer"
        second.write_text("second tool")
        (self.payload / "Scripts/lua/last.lua").write_text("added")
        script = self.root / "Library/Application Support/SpliceKit/lua/last.lua"
        early = phase.endswith("-first-consumer") or phase == "hold-fallback-tool-gap-consumer"
        reverse_gap = phase == "hold-fallback-reverse-gap-consumer"
        embedded = phase == "hold-fallback-embedded-consumer"
        app_gap = phase == "hold-fallback-consumer" or embedded
        embedded_tool = "Contents/Frameworks/SpliceKit.framework/Versions/A/Resources/reader"
        if embedded:
            shutil.copy2(self.stock, self.destination / embedded_tool)
        expected = "old" if early or reverse_gap else "new"
        error = "embedded SpliceKit tool" if embedded else "shared SpliceKit tool"
        with ExitStack() as consumers:
            with self.paused([self.probe, "update", self.root, phase], error) as messages:
                self.assertEqual(self.destination.exists(), not app_gap)
                helper = tools / ("beat-detector" if reverse_gap else "whisper-transcriber")
                if embedded:
                    helper, = self.destination.parent.glob(".SpliceKit-*/FCP.app/" + embedded_tool)
                consumers.enter_context(self.paused([helper, "--consumer-fixture",
                                                     tools / "Tokenizer.bundle/version", expected]))
            self.assertIn("Click Back", messages[0])
            self.assertEqual(self.invoke("pending"), "true")
            self.deployment("check", refused=True)
            self.assertIn(error, self.invoke("restore" if embedded else "update", "consumer", success=False))
            if embedded:
                self.assertFalse(self.destination.exists())
                self.assertEqual(self.invoke("recovery"), "true FCP.app")
            elif phase.endswith("-retire-consumer"):
                self.assertFalse(os.path.samestat(app, self.destination.stat()))
            else:
                self.assertTrue(os.path.samestat(app, self.destination.stat()))
                if app_gap:
                    self.assertEqual(self.invoke("recovery"), "false FCP.app")
            if early:
                self.assertEqual(second.read_text(), "second tool")
            if phase == "hold-fallback-tool-gap-consumer":
                self.assertFalse(previous.exists())
            else:
                self.assertEqual(previous.read_bytes(), self.stock.read_bytes())
            if reverse_gap:
                self.assertFalse((tools / "whisper-transcriber").exists())
            self.assertEqual(script.exists(), not (early or reverse_gap or phase.endswith("-reversing-consumer")))
            self.assertEqual((tools / "Tokenizer.bundle/version").read_text(), expected)
        # One offline repair or restore after the reader has exited.
        self.invoke("restore" if embedded else "update", "consumer")
        self.assertEqual(self.invoke("pending"), "false")
        self.assertEqual(self.invoke("recovery"), "false none")
        self.deployment()
        self.invoke("access", "consumer")
        self.assertEqual(previous.read_bytes(), self.stock.read_bytes())
        self.assertEqual(second.read_bytes(), self.stock.read_bytes())
        self.assertEqual((tools / "Tokenizer.bundle/version").read_text(), "new")
        self.assertEqual(script.read_text(), "added")

    def test_real_helper_starting_after_last_companion_prevents_app_promotion(self):
        self.check_late_consumer("hold-consumer")

    def test_consumer_starting_in_exclusive_app_gap_restores_previous_editor(self):
        self.check_late_consumer("hold-fallback-consumer")

    def test_displaced_editor_reader_prevents_refilling_vacancy_until_restore(self):
        self.check_late_consumer("hold-fallback-embedded-consumer")

    def test_reader_before_second_tool_blocks_next_promotion_and_rollback(self):
        self.check_late_consumer("hold-first-consumer")

    def test_reader_before_second_tool_blocks_next_exclusive_promotion(self):
        self.check_late_consumer("hold-fallback-first-consumer")

    def test_reader_in_exclusive_tool_gap_defers_final_move(self):
        self.check_late_consumer("hold-fallback-tool-gap-consumer")

    def test_reader_during_rollback_keeps_its_resource(self):
        self.check_late_consumer("hold-reversing-consumer")

    def test_reader_during_exclusive_rollback_keeps_its_resource(self):
        self.check_late_consumer("hold-fallback-reversing-consumer")

    def test_reader_in_reverse_exclusive_gap_defers_remaining_moves(self):
        self.check_late_consumer("hold-fallback-reverse-gap-consumer")

    def test_reader_after_editor_move_defers_retirement(self):
        self.check_late_consumer("hold-retire-consumer")

    def test_reader_after_exclusive_editor_move_defers_retirement(self):
        self.check_late_consumer("hold-fallback-retire-consumer")

    def test_deployment_lock_excludes_swift_across_editions_until_release(self):
        self.fixture()
        self.destination.parent.mkdir(parents=True)
        lock = self.destination.parent / ".splicekit-install.lock"
        with self.paused(self.deployment_command("hold")):
            identity = lock.stat()
            before = self.snapshot()
            message = self.invoke("install", "ok", success=False, timeout=5)
            self.assertIn("Can’t lock the SpliceKit installation", message)
            self.assertEqual(self.snapshot(), before)
        self.invoke("install", "ok")
        other = self.original.with_name("Other.app")
        shutil.copytree(self.original, other)
        self.change_plist(other, CFBundleIdentifier="com.apple.FinalCutApp")
        script = self.root / "Library/Application Support/SpliceKit/lua/example.lua"
        script.write_text("custom")
        with self.paused(self.deployment_command("hold")):
            before = self.snapshot()
            for action in ("install", "update", "rebuild", "restore", "access"):
                with self.subTest(action=action):
                    scenario = "other-ok" if action == "install" else "ok"
                    message = self.invoke(action, scenario, success=False, timeout=5)
                    self.assertIn("Can’t lock the SpliceKit installation", message)
                    self.assertEqual(self.snapshot(), before)
        self.invoke("update", "ok")
        self.invoke("install", "other-ok")
        self.invoke("access")
        self.assertEqual(script.read_text(), "custom")
        self.assertTrue(os.path.samestat(identity, lock.stat()))
        self.deployment()

    def test_swift_lock_excludes_deployment_before_and_after_shared_marker(self):
        self.fixture()
        self.invoke("install", "ok")
        lock = self.destination.parent / ".splicekit-install.lock"
        identity = lock.stat()
        self.assertEqual(identity.st_nlink, 1)
        self.assertEqual(identity.st_mode & 0o777, 0o600)
        for phase in ("hold-staging", "hold-cleanup", "hold-access"):
            action = "access" if phase == "hold-access" else "update"
            with self.subTest(phase=phase):
                with self.paused([self.probe, action, self.root, phase]):
                    self.assertFalse((self.destination.parent / ".SpliceKit-install-pending").exists())
                    before = self.snapshot()
                    self.assertIn("refused lock", self.deployment(refused=True))
                    self.assertEqual(self.snapshot(), before)
                self.deployment()
                self.assertTrue(os.path.samestat(identity, lock.stat()))

    def test_swift_lock_excludes_deployment_during_rollback(self):
        self.fixture()
        self.invoke("install", "ok")
        tool = self.destination.parent / "tools/silence-detector"
        tool.write_text("previous tool")
        original = self.destination.stat()
        with self.paused([self.probe, "update", self.root, "hold-rollback"], "previous files were preserved"):
            self.assertTrue((self.destination.parent / ".SpliceKit-install-pending").is_file())
            self.assertEqual(tool.read_bytes(), self.stock.read_bytes())
            before = self.snapshot()
            self.assertIn("refused lock", self.deployment(refused=True))
            self.assertEqual(self.snapshot(), before)
        self.assertEqual(tool.read_text(), "previous tool")
        self.assertTrue(os.path.samestat(original, self.destination.stat()))
        self.deployment()
        self.invoke("update", "ok")
        self.assertEqual(tool.read_bytes(), self.stock.read_bytes())

    def test_deployment_and_swift_agree_on_unicode_recovery_name(self):
        self.fixture()
        self.destination.parent.mkdir(parents=True)
        basename = "Éditeur CAFÉ.app"
        expected = ".SpliceKit-recovery-" + hashlib.sha256(basename.lower().encode("utf-8")).hexdigest()
        for form in ("NFC", "NFD"):
            with self.subTest(form=form):
                spelling = unicodedata.normalize(form, basename)
                self.assertEqual(self.invoke("record", spelling), expected)
                self.assertEqual(self.deployment("record", spelling), expected)

    def test_deployment_preserves_swift_recovery_and_retries_only_after_repair(self):
        self.two_offline_copies()
        self.interrupt("update", "fallback-FCP.app")
        saved, = self.destination.parent.glob(".SpliceKit-*/Replacement-*.app")
        saved_identity = saved.stat()
        before = self.snapshot()
        self.deployment(refused=True)
        self.assertEqual(self.snapshot(), before)
        self.invoke("update", "other-ok")
        self.assertEqual(self.invoke("pending"), "false")
        before = self.snapshot()
        self.deployment(refused=True)
        self.assertEqual(self.snapshot(), before)
        self.invoke("restore", "ok")
        self.deployment()
        self.assertTrue(os.path.samestat(saved_identity, saved.stat()))
        self.assertEqual(self.script.read_text(), "custom")
        for name in (".SpliceKit-install-pending", self.invoke("record", "FCP.app")):
            marker = self.destination.parent / name
            for dangling in (False, True):
                with self.subTest(name=name, dangling=dangling):
                    if dangling:
                        marker.symlink_to(self.root / "missing")
                    else:
                        marker.write_text("personal")
                    before = self.snapshot()
                    self.deployment(refused=True)
                    self.assertEqual(self.snapshot(), before)
                    marker.unlink()
        self.deployment()

    def two_offline_copies(self):
        self.fixture()
        self.invoke("install", "ok")
        creator = self.original.with_name("Other.app")
        shutil.copytree(self.original, creator)
        self.change_plist(creator, CFBundleIdentifier="com.apple.FinalCutApp")
        (creator / "Contents/Resources/fixture.txt").write_text("other edition")
        self.invoke("install", "other-ok")
        self.original.parent.rename(self.root / "Offline")
        (self.payload / "tools/insert_dylib").unlink()
        self.script = self.root / "Library/Application Support/SpliceKit/lua/example.lua"
        self.script.write_text("custom")
        return self.destination.with_name("Other.app")

    def test_other_edition_repair_does_not_hide_interruption_before_old_app_moves(self):
        other = self.two_offline_copies()
        original = self.destination.stat().st_ino
        self.interrupt("update", "fallback-incoming")
        self.assertEqual(self.destination.stat().st_ino, original)
        self.assertIn("Finish repairing", self.invoke("access", "other-ok", success=False))
        self.invoke("update", "other-ok")
        self.assertEqual(self.invoke("pending"), "false")
        self.invoke("access", "other-ok")
        self.assertIn("Finish repairing", self.invoke("access", success=False))
        self.assertEqual(self.invoke("status"), "updateAvailable false false true")
        self.assertEqual(self.invoke("recovery"), "false FCP.app")
        self.invoke("update", "missing")
        self.invoke("access")
        self.assertEqual(self.invoke("status"), "current true false false")
        self.assertEqual((other / "Contents/Resources/fixture.txt").read_text(), "other edition")
        self.assertEqual(self.script.read_text(), "custom")

    def test_restore_missing_copy_offline_after_other_edition_repair_and_second_exit(self):
        other = self.two_offline_copies()
        self.interrupt("update", "fallback-FCP.app")
        self.assertFalse(self.destination.exists())
        self.assertEqual(self.invoke("status"), "notInstalled false false true")
        self.assertEqual(self.invoke("recovery"), "true FCP.app")
        backup, = self.destination.parent.glob(".SpliceKit-*/FCP.app")
        saved, = self.destination.parent.glob(".SpliceKit-*/Replacement-*.app")
        self.invoke("update", "other-ok")
        other_inode = other.stat().st_ino
        self.assertEqual(self.invoke("pending"), "false")
        self.assertEqual(self.invoke("recovery"), "true FCP.app")
        self.assertIn("verify the saved app", self.invoke("restore", "invalid", success=False))
        self.assertEqual(self.invoke("recovery"), "true FCP.app")
        self.interrupt("restore", "structure-analyzer")
        self.assertFalse(self.destination.exists())
        self.assertEqual(self.invoke("recovery"), "true FCP.app")
        self.invoke("restore", "missing")
        self.assertEqual(self.invoke("status"), "current true false false")
        self.assertEqual(self.invoke("recovery"), "false none")
        self.assertEqual(self.invoke("pending"), "false")
        self.assertEqual(other.stat().st_ino, other_inode)
        self.assertEqual(self.script.read_text(), "custom")
        for app in (backup, saved, self.destination):
            self.assertEqual((app / "Contents/Resources/fixture.txt").read_text(), "original")

    def test_offline_restore_after_failed_or_interrupted_compensation(self):
        self.two_offline_copies()
        self.interrupt("update", "fallback-rollback")
        self.assertEqual(self.invoke("recovery"), "true FCP.app")
        self.invoke("restore", "missing")
        self.assertIn("recovery folder", self.invoke("update", "fallback-failed-rollback", success=False))
        self.assertFalse(self.destination.exists())
        self.assertEqual(self.invoke("recovery"), "true FCP.app")
        self.invoke("restore", "missing")
        self.assertEqual(self.invoke("status"), "current true false false")
        self.assertEqual(self.script.read_text(), "custom")

    def test_recovery_rejects_substituted_app_links_and_unrecognized_records(self):
        other = self.two_offline_copies()
        self.interrupt("update", "fallback-FCP.app")
        record, = self.destination.parent.glob(".SpliceKit-recovery-*")
        data = record.read_bytes()
        saved, = self.destination.parent.glob(".SpliceKit-*/Replacement-*.app")
        prior = self.root / "Retained.app"
        saved.rename(prior)
        saved.symlink_to(other, target_is_directory=True)
        self.assertIn("verify the saved app", self.invoke("restore", "ok", success=False))
        saved.unlink()
        shutil.copytree(prior, saved, symlinks=True)
        self.assertIn("verify the saved app", self.invoke("restore", "ok", success=False))
        self.assertEqual(record.read_bytes(), data)
        self.assertFalse(self.destination.exists())
        record.write_bytes(b"unrecognized")
        self.assertEqual(self.invoke("recovery"), "false none")
        self.invoke("restore", "ok", success=False)
        self.assertEqual(record.read_bytes(), b"unrecognized")
        self.assertTrue(prior.is_dir())
        self.assertEqual((other / "Contents/Resources/fixture.txt").read_text(), "other edition")

    def check_split_installation(self, prefix):
        self.fixture()
        self.invoke("install", prefix + "ok")
        lua = self.root / "Library/Application Support/SpliceKit/lua"
        (lua / "example.lua").write_text("my own script")
        (self.payload / "Scripts/lua/example.lua").write_text("changed upstream")
        (self.payload / "Scripts/lua/new.lua").write_text("new example")
        package = self.payload / "tools/parakeet-transcriber"
        package.unlink()
        package.mkdir()
        (package / "Package.swift").write_text("updated source")
        cache = self.root / "Library/Caches/SpliceKit/tools/parakeet-transcriber"
        cache.mkdir(parents=True)
        (cache / "Package.swift").write_text("old source")
        (cache / "local").write_text("keep")

        # Force the exclusive-rename fallback, including the reverse move of
        # the cache file. Only the last change (the app) should fail.
        message = self.invoke("update", prefix + "fallback-stop-at-app", success=False)
        self.assertIn("FCP.app", message)
        self.assertIn("preserved", message)
        self.assertEqual((lua / "example.lua").read_text(), "my own script")
        self.assertFalse((lua / "new.lua").exists())
        self.assertEqual((cache / "Package.swift").read_text(), "old source")
        self.assertEqual(self.invoke("pending"), "false")
        self.invoke("update", prefix + "fallback-ok")
        self.assertEqual((lua / "example.lua").read_text(), "my own script")
        self.assertEqual((lua / "new.lua").read_text(), "new example")
        self.assertEqual((cache / "Package.swift").read_text(), "updated source")
        self.assertEqual((cache / "local").read_text(), "keep")
        self.assertFalse(list((self.root / "Library").rglob(".SpliceKit-*")))
        self.assertFalse(list(self.destination.parent.glob(".SpliceKit-*")))

    def test_split_home_rejects_cross_device_moves_during_update_and_rollback(self):
        self.check_split_installation("split-")

    def test_new_lua_file_created_during_publication_survives_rollback_and_retry(self):
        self.fixture()
        self.invoke("install", "ok")
        examples = self.payload / "Scripts/lua/examples"
        examples.mkdir()
        (examples / "added.lua").write_text("bundled")
        installed = self.root / "Library/Application Support/SpliceKit/lua/examples"
        tool = self.destination.parent / "tools/silence-detector"
        tool.write_text("previous")
        self.assertIn("added.lua", self.invoke("update", "late-lua-edit", success=False))
        self.assertEqual((installed / "added.lua").read_text(), "my script")
        self.assertEqual(tool.read_text(), "previous")
        (examples / "another.lua").write_text("new example")
        self.invoke("update", "ok")
        self.assertEqual((installed / "added.lua").read_text(), "my script")
        self.assertEqual((installed / "another.lua").read_text(), "new example")
        self.assertEqual(tool.read_bytes(), self.stock.read_bytes())

    def user_save(self, path, *, atomic):
        """Preserve file length and mtime. Only the atomic save changes inode."""
        prior = path.stat()
        contents = path.read_bytes()
        changed = b"!" + contents[1:]
        self.assertNotEqual(contents, changed)
        if atomic:
            replacement = path.with_name("editor-save")
            replacement.write_bytes(changed)
            os.replace(replacement, path)
        else:
            with path.open("r+b") as handle:
                handle.write(changed)
        os.utime(path, ns=(prior.st_atime_ns, prior.st_mtime_ns))
        self.assertEqual(prior.st_size, path.stat().st_size)
        self.assertEqual(prior.st_mtime_ns, path.stat().st_mtime_ns)
        self.assertEqual(os.path.samestat(prior, path.stat()), not atomic)
        return changed

    def new_script_update(self):
        self.fixture()
        self.invoke("install", "ok")
        self.original.rename(self.root / "Disconnected.app")
        (self.payload / "tools/insert_dylib").unlink()
        relative = "lib/skducking_4_1.lua"
        source = self.payload / "Scripts/lua" / relative
        source.parent.mkdir()
        shutil.copy2(ROOT / "Lua Scripts" / relative, source)
        self.script = self.root / "Library/Application Support/SpliceKit/lua" / relative
        self.tool = self.destination.parent / "tools/silence-detector"
        self.tool.write_text("old tool")
        return source.read_bytes()

    def check_promoted_lua_conflict(self, *, atomic):
        bundled = self.new_script_update()
        original = self.destination.stat()
        with self.paused([self.probe, "update", self.root, "hold-script-failure"], "recovery folder") as messages:
            self.assertEqual(self.script.read_bytes(), bundled)
            edited = self.user_save(self.script, atomic=atomic)
        self.assertTrue(os.path.samestat(original, self.destination.stat()))
        self.assertEqual(self.tool.read_text(), "old tool")
        self.assertEqual(self.script.read_bytes(), edited)
        saved, = self.destination.parent.glob(".SpliceKit-*/Incoming-*/skducking_4_1.lua.saved")
        self.assertEqual(saved.read_bytes(), bundled)
        self.assertIn(str(saved.parent.parent), messages[0])
        self.assertIn(str(self.script), messages[0])
        self.assertNotIn("previous files were preserved", messages[0])
        self.assertEqual(self.invoke("pending"), "true")
        self.deployment(refused=True)
        self.invoke("update", "missing")
        self.assertEqual(self.script.read_bytes(), edited)
        self.assertEqual(saved.read_bytes(), bundled)
        self.assertEqual(self.invoke("pending"), "false")
        self.deployment()

    def test_promoted_lua_atomic_save_survives_failure_and_offline_repair(self):
        self.check_promoted_lua_conflict(atomic=True)

    def test_promoted_lua_in_place_save_survives_failure_and_offline_repair(self):
        self.check_promoted_lua_conflict(atomic=False)

    def test_unchanged_promoted_lua_rolls_back_and_retries_without_recovery(self):
        bundled = self.new_script_update()
        with self.paused([self.probe, "update", self.root, "hold-script-failure"], "previous files were preserved"):
            self.assertEqual(self.script.read_bytes(), bundled)
        self.assertEqual(self.tool.read_text(), "old tool")
        self.assertFalse(self.script.exists())
        self.assertFalse(list(self.destination.parent.glob(".SpliceKit-*")))
        self.deployment()
        self.invoke("update", "missing")
        self.assertEqual(self.script.read_bytes(), bundled)
        self.assertEqual(self.tool.read_bytes(), self.stock.read_bytes())

    def check_late_script_writer(self):
        bundled = self.new_script_update()
        support = self.root / "Library/Application Support/SpliceKit"
        with ExitStack() as files:
            with self.paused([self.probe, "update", self.root, "hold-script-failure"],
                             "previous files were preserved") as messages:
                writer = files.enter_context(self.script.open("r+b"))
                opened = os.fstat(writer.fileno())
                self.assertEqual(self.script.read_bytes(), bundled)
            # First write only after the publisher has finished all cleanup.
            self.assertFalse(self.script.exists())
            self.assertEqual(self.invoke("pending"), "false")
            writer.write(b"late save")
            writer.truncate()
            writer.flush()
            os.fsync(writer.fileno())
        archive, = support.glob("Recovered Scripts */*-skducking_4_1.lua.saved")
        self.assertIn(str(archive.parent), messages[0])
        self.assertTrue(os.path.samestat(opened, archive.stat()))
        self.assertEqual(archive.read_bytes(), b"late save")
        self.assertNotIn((support / "lua").resolve(), archive.resolve().parents)
        self.assertEqual(self.tool.read_text(), "old tool")
        self.invoke("update", "missing")
        self.assertEqual(self.script.read_bytes(), bundled)
        self.assertEqual(archive.read_bytes(), b"late save")
        self.assertFalse(archive.samefile(self.script))

    def test_open_lua_writer_remains_reachable_after_rollback_cleanup(self):
        self.check_late_script_writer()

    @unittest.skipUnless(os.environ.get("SPLICEKIT_TEST_SECOND_VOLUME"), "requires a second disposable volume")
    def test_open_lua_writer_retained_on_script_volume_when_app_is_elsewhere(self):
        with publisher_witness.fixture_directory(publisher_witness.SECOND) as other:
            self.assertNotEqual(self.root.stat().st_dev, Path(other).stat().st_dev)
            (self.root / "Applications").symlink_to(other, target_is_directory=True)
            self.check_late_script_writer()

    def check_changed_tool(self, phase, *, atomic):
        self.fixture()
        self.invoke("install", "ok")
        original = self.destination.stat()
        tool = self.destination.parent / "tools/SpliceKitMixer"
        tool.write_bytes(b"previous version")
        shutil.copy2(self.linked, self.payload / "tools/SpliceKitMixer")
        incoming = (self.payload / "tools/SpliceKitMixer").read_bytes()
        with self.paused([self.probe, "update", self.root, phase], "recovery folder") as messages:
            edited = self.user_save(tool, atomic=atomic)
            user_identity = tool.stat()
        self.assertTrue(os.path.samestat(original, self.destination.stat()))
        self.assertEqual(self.invoke("pending"), "true")
        recovery, = [p for p in self.destination.parent.glob(".SpliceKit-*") if p.is_dir()]
        self.assertIn(str(recovery), messages[0])
        self.assertIn("SpliceKitMixer", messages[0])
        # The competing save can land before the precheck, inside a swap,
        # or in the middle of three exclusive renames.
        paths = [p for p in [tool, *recovery.iterdir()] if p.is_file()]
        changed, = [p for p in paths if os.path.samestat(user_identity, p.stat())]
        self.assertEqual(changed.read_bytes(), edited)
        self.assertIn(incoming, [p.read_bytes() for p in paths])
        if phase.endswith("publish"):
            self.assertEqual(changed, tool)
            self.assertEqual((recovery / tool.name).read_bytes(), incoming)
        if phase == "hold-swap-change":
            self.assertIn(changed, (tool, recovery / tool.name))
            in_staging = changed == recovery / tool.name
            # This case checks a competing save. Only the separate native
            # publisher receipt witnesses an actual syscall and fallback.
            print(f"Substitution retained at the staged path = {in_staging}", file=sys.stderr, flush=True)
            if os.environ.get("SPLICEKIT_TEST_EXPECT_SWAP") == "1":
                self.assertTrue(in_staging, "Expected the competing save at the staged path")
        if phase == "hold-fallback-change":
            self.assertEqual(changed, recovery / tool.name)
        self.invoke("update", "ok")
        self.assertEqual(tool.read_bytes(), incoming)
        retained = [p for p in self.destination.parent.glob(".SpliceKit-*/SpliceKitMixer")
                    if os.path.samestat(user_identity, p.stat())]
        self.assertEqual(len(retained), 1)
        self.assertEqual(retained[0].read_bytes(), edited)
        self.assertEqual(self.invoke("pending"), "false")

    def test_atomic_tool_replacement_after_staging_preserves_incoming_and_user_versions(self):
        self.check_changed_tool("hold-publish", atomic=True)

    def test_in_place_tool_edit_after_staging_blocks_exclusive_replacement(self):
        self.check_changed_tool("hold-fallback-publish", atomic=False)

    def test_tool_substitution_at_swap_is_detected_even_after_the_last_check(self):
        self.check_changed_tool("hold-swap-change", atomic=True)

    def test_tool_substitution_inside_exclusive_fallback_retains_both_versions(self):
        self.check_changed_tool("hold-fallback-change", atomic=True)

    def test_nested_resource_in_place_edit_blocks_replacement_of_whole_bundle(self):
        self.fixture()
        bundle = self.payload / "tools/Tokenizer.bundle"
        bundle.mkdir()
        (bundle / "data").write_bytes(b"original nested resource")
        self.invoke("install", "ok")
        (bundle / "data").write_bytes(b"new version")
        installed = self.destination.parent / "tools/Tokenizer.bundle/data"
        with self.paused([self.probe, "update", self.root, "hold-publish"], "recovery folder"):
            edited = self.user_save(installed, atomic=False)
        self.assertEqual(installed.read_bytes(), edited)
        incoming, = self.destination.parent.glob(".SpliceKit-*/Tokenizer.bundle/data")
        self.assertEqual(incoming.read_bytes(), b"new version")
        self.invoke("update", "ok")
        self.assertEqual(installed.read_bytes(), b"new version")
        self.assertIn(edited, [p.read_bytes() for p in self.destination.parent.glob(".SpliceKit-*/Tokenizer.bundle/data")])

    def test_edit_inside_reverse_swap_is_retained_on_either_filesystem(self):
        self.fixture()
        self.invoke("install", "ok")
        tool = self.destination.parent / "tools/silence-detector"
        tool.write_bytes(b"old tool")
        with self.paused([self.probe, "update", self.root, "hold-rollback"], "recovery folder"):
            edited = self.user_save(tool, atomic=False)
        staged, = self.destination.parent.glob(".SpliceKit-*/silence-detector")
        self.assertEqual({tool.read_bytes(), staged.read_bytes()}, {edited, b"old tool"})
        self.assertEqual(self.invoke("pending"), "true")
        self.invoke("update", "ok")
        self.assertEqual({p.read_bytes() for p in self.destination.parent.glob(".SpliceKit-*/silence-detector")},
                         {edited, b"old tool"})

    def test_changed_backup_after_app_promotion_stops_cleanup_and_preserves_marker(self):
        self.fixture()
        self.invoke("install", "ok")
        tool = self.destination.parent / "tools/SpliceKitMixer"
        tool.write_text("previous version")
        with self.paused([self.probe, "update", self.root, "hold-retire"], "recovery files") as messages:
            backup, = self.destination.parent.glob(".SpliceKit-*/SpliceKitMixer")
            edited = self.user_save(backup, atomic=False)
        self.assertIn(str(backup.parent), messages[0])
        self.assertEqual(backup.read_bytes(), edited)
        self.assertEqual(tool.read_bytes(), self.stock.read_bytes())
        self.assertEqual(self.invoke("pending"), "true")
        self.invoke("update", "ok")
        self.assertEqual(backup.read_bytes(), edited)
        self.assertEqual(self.invoke("pending"), "false")

    def test_live_tool_edited_after_app_promotion_keeps_previous_version_until_repair(self):
        self.fixture()
        self.invoke("install", "ok")
        tool = self.destination.parent / "tools/SpliceKitMixer"
        tool.write_bytes(b"old mixer")
        with self.paused([self.probe, "update", self.root, "hold-retire"], "recovery files"):
            edited = self.user_save(tool, atomic=False)
        backup, = self.destination.parent.glob(".SpliceKit-*/SpliceKitMixer")
        self.assertEqual(backup.read_bytes(), b"old mixer")
        self.assertEqual(tool.read_bytes(), edited)
        self.assertEqual(self.invoke("pending"), "true")
        self.invoke("update", "ok")
        self.assertEqual(tool.read_bytes(), self.stock.read_bytes())
        self.assertEqual({p.read_bytes() for p in self.destination.parent.glob(".SpliceKit-*/SpliceKitMixer")},
                         {edited, b"old mixer"})

    def test_post_promotion_user_file_in_staging_is_never_recursively_deleted(self):
        self.fixture()
        self.invoke("install", "ok")
        with self.paused([self.probe, "update", self.root, "hold-retire"], "recovery files"):
            backup, = self.destination.parent.glob(".SpliceKit-*/SpliceKitMixer")
            personal = backup.parent / "notes"
            personal.write_bytes(b"inspect before removing")
        self.assertEqual(personal.read_bytes(), b"inspect before removing")
        self.assertTrue(backup.is_file())
        self.assertEqual(self.invoke("pending"), "true")
        self.invoke("update", "ok")
        self.assertEqual(personal.read_bytes(), b"inspect before removing")

    def test_prepublication_cleanup_cannot_claim_scratch_names_it_did_not_create(self):
        self.fixture()
        self.invoke("install", "ok")
        parent = self.destination.parent
        original = self.destination.stat()
        running = self.root / "running"
        with self.paused([self.probe, "update", self.root, "hold-staging"], "copy is running"):
            first, = parent.glob(".SpliceKit-*")
            for name in ("main.c", "insert_dylib"):
                (first / name).write_text("unrelated")
            running.touch()
        running.unlink()
        with self.paused([self.probe, "update", self.root, "hold-staging"], "FCP.app"):
            second, = [p for p in parent.glob(".SpliceKit-*") if p != first]
            (second / "FCP.app").mkdir()
            (second / "FCP.app/notes").write_text("personal")
        self.assertTrue(os.path.samestat(original, self.destination.stat()))
        self.assertEqual(self.invoke("pending"), "false")
        self.invoke("update", "ok")
        for name in ("main.c", "insert_dylib"):
            self.assertEqual((first / name).read_text(), "unrelated")
        self.assertEqual((second / "FCP.app/notes").read_text(), "personal")

    def test_in_place_edit_to_pending_marker_after_last_move_stops_cleanup(self):
        self.fixture()
        self.invoke("install", "ok")
        marker = self.destination.parent / ".SpliceKit-install-pending"
        with self.paused([self.probe, "update", self.root, "hold-retire"], "recovery files"):
            edited = self.user_save(marker, atomic=False)
        self.assertEqual(marker.read_bytes(), edited)
        self.assertTrue(list(self.destination.parent.glob(".SpliceKit-*/SpliceKitMixer")))
        self.invoke("update", "ok", success=False)
        self.assertEqual(marker.read_bytes(), edited)

    def replace_during_retirement(self, operation, scenario, path):
        with self.paused([self.probe, operation, self.root, scenario], "Couldn’t safely clear") as messages:
            original_data = path.read_bytes()
            saved = self.root / "writer-copy"
            saved.write_bytes(original_data)
            identity = saved.stat()
            os.replace(saved, path)
        self.assertIn(str(path), messages[0])
        self.assertTrue(os.path.samestat(identity, path.stat()))
        self.assertEqual(path.read_bytes(), original_data)
        self.assertEqual(self.invoke("pending"), "true")
        self.deployment(refused=True)
        self.invoke("update", "missing")
        self.assertFalse(path.exists())
        self.assertEqual(self.invoke("pending"), "false")
        self.deployment()

    def test_pending_marker_substituted_during_retirement_survives_until_retry(self):
        self.fixture()
        self.invoke("install", "ok")
        marker = self.destination.parent / ".SpliceKit-install-pending"
        self.replace_during_retirement("update", "hold-marker-retirement", marker)

    def test_app_receipt_substituted_during_offline_restore_survives_until_retry(self):
        self.two_offline_copies()
        self.interrupt("update", "fallback-FCP.app")
        record, = self.destination.parent.glob(".SpliceKit-recovery-*")
        saved, = self.destination.parent.glob(".SpliceKit-*/Replacement-*.app")
        self.replace_during_retirement("restore", "hold-receipt-retirement", record)
        self.assertTrue(saved.is_dir())
        self.assertEqual(self.invoke("status"), "current true false false")

    def test_after_interruption_offline_repair_keeps_changed_tool_and_previous_backup(self):
        self.fixture()
        self.invoke("install", "ok")
        self.original.rename(self.root / "Disconnected.app")
        (self.payload / "tools/insert_dylib").unlink()
        tool = self.destination.parent / "tools/SpliceKitMixer"
        tool.write_text("before interruption")
        self.interrupt("update", tool.name)
        edited = self.user_save(tool, atomic=False)
        result = self.invoke("update", "missing")
        backups = list(self.destination.parent.glob(".SpliceKit-*/SpliceKitMixer"))
        self.assertEqual({p.read_bytes() for p in backups}, {edited, b"before interruption"})
        self.assertIn(str(next(p.parent for p in backups if p.read_bytes() == edited)), result)
        self.assertEqual(tool.read_bytes(), self.stock.read_bytes())
        self.assertEqual(self.invoke("pending"), "false")

    def test_offline_restore_rechecks_exact_saved_contents_even_with_valid_signature(self):
        self.two_offline_copies()
        self.interrupt("update", "fallback-FCP.app")
        saved, = self.destination.parent.glob(".SpliceKit-*/Replacement-*.app")
        resource = saved / "Contents/Resources/fixture.txt"
        original = resource.read_bytes()
        edited = self.user_save(resource, atomic=False)
        self.assertIn("verify the saved app", self.invoke("restore", "trust-saved-signature", success=False))
        self.assertEqual(resource.read_bytes(), edited)
        self.assertFalse(self.destination.exists())
        self.assertEqual(self.invoke("recovery"), "true FCP.app")
        resource.write_bytes(original)
        self.invoke("restore", "missing")
        self.assertEqual(self.invoke("status"), "current true false false")

    def test_recovery_record_identity_is_pinned_and_legacy_records_still_restore(self):
        self.two_offline_copies()
        self.interrupt("update", "fallback-FCP.app")
        record, = self.destination.parent.glob(".SpliceKit-recovery-*")
        with self.paused([self.probe, "restore", self.root, "hold-selection"], "Recovery information changed"):
            other = record.with_suffix(".copy")
            shutil.copy2(record, other)
            os.replace(other, record)
        self.assertTrue(record.is_file())
        self.assertFalse(self.destination.exists())
        data = json.loads(record.read_bytes())
        self.assertIn("incomingDigest", data)
        del data["incomingDigest"]
        record.write_text(json.dumps(data))
        self.invoke("restore", "missing")
        self.assertEqual(self.invoke("status"), "current true false false")

    def test_failed_fallback_retry_restores_exact_previous_receipt(self):
        self.two_offline_copies()
        self.interrupt("update", "fallback-incoming")
        record, = self.destination.parent.glob(".SpliceKit-recovery-*")
        saved, = self.destination.parent.glob(".SpliceKit-*/Replacement-*.app")
        identity, data = record.stat(), record.read_bytes()
        original = self.destination.stat()
        message = self.invoke("update", "fallback-retry-failure", success=False)
        self.assertIn("previous files were preserved", message)
        self.assertTrue(os.path.samestat(original, self.destination.stat()))
        self.assertTrue(os.path.samestat(identity, record.stat()))
        self.assertEqual(record.read_bytes(), data)
        self.assertEqual(self.invoke("pending"), "true")
        self.invoke("update", "fallback-ok")
        retired, = self.destination.parent.glob(".SpliceKit-*/PreviousRecovery.json")
        self.assertTrue(os.path.samestat(identity, retired.stat()))
        self.assertEqual(retired.read_bytes(), data)
        self.assertTrue(saved.is_dir())
        self.assertFalse(record.exists())
        self.assertEqual(self.invoke("status"), "current true false false")

    @unittest.skipUnless(os.environ.get("SPLICEKIT_TEST_SECOND_VOLUME"), "requires a second disposable volume")
    def test_split_home_on_two_volumes(self):
        with publisher_witness.fixture_directory(publisher_witness.SECOND) as other:
            home_device, app_device = self.root.stat().st_dev, Path(other).stat().st_dev
            print(f"Fixture home {self.root} on device {home_device}, Applications {other} on device {app_device}",
                  file=sys.stderr, flush=True)
            self.assertNotEqual(home_device, app_device)
            (self.root / "Applications").symlink_to(other, target_is_directory=True)
            self.check_split_installation("")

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
        self.assertTrue(self.invoke("helper", "10").endswith("/tools/insert_dylib"))

    def test_missing_broken_and_retry_after_installation(self):
        self.assertIn("Open Installer", self.invoke("helper", "10", success=False))
        self.assertIn("Locations", self.invoke("helper", "2", success=False))
        self.assertIn("fixture download failed", self.invoke("helper", "0", success=False))

    def selected_tools_issue(self, selection):
        # Feed the real shell decision and diagnostic into the Swift code
        # controlling the installer button. All Apple commands are stand-ins.
        script = (ROOT / "Scripts/developer-tools.sh").read_text()
        script = script.replace("/usr/bin/xcode-select --print-path", 'echo "$SELECTION"')
        script = script.replace("/usr/bin/xcode-select --install", "false")
        script = script.replace("/usr/bin/xcrun ", "false ")
        self.assertNotIn("/usr/bin/xcode-select", script)
        self.assertNotIn("/usr/bin/xcrun", script.replace("$selected/usr/bin/xcrun", ""))
        probe = self.root / "developer-tools.sh"
        probe.write_text(script)
        result = subprocess.run(["/bin/bash", probe, "patcher"], stdin=subprocess.DEVNULL,
                                env=dict(HOME=str(self.root), TMPDIR=str(self.root), PATH="/bin:/usr/bin",
                                         SELECTION=str(selection)), stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, timeout=5)
        return self.invoke("helper", str(result.returncode), result.stdout, success=False)

    def test_stale_or_incomplete_standalone_tools_offer_installer_after_cancellation(self):
        selected = self.root / "CommandLineTools"
        self.assertIn("Open Installer", self.selected_tools_issue(selected))
        selected.mkdir()
        self.assertIn("Open Installer", self.selected_tools_issue(selected))
        self.assertIn("cancel", self.invoke("request", "0"))
        self.assertIn("Open Installer", self.selected_tools_issue(selected))
        self.assertIn("fixture download failed", self.invoke("helper", "0", success=False))

    def test_missing_xcode_selection_offers_reset_guidance_without_installer(self):
        selected = self.root / "Moved Xcode.app/Contents/Developer"
        issue = self.selected_tools_issue(selected)
        self.assertIn(str(selected), issue)
        self.assertIn("xcode-select --reset", issue)
        self.assertIn("Locations", issue)
        self.assertNotIn("Open Installer", issue)
        self.assertNotIn("--install", issue)

    def test_standalone_sdk_failure_keeps_repair_guidance_without_installer(self):
        selected = self.root / "CommandLineTools"
        (selected / "usr/bin").mkdir(parents=True)
        for name in ("clang", "xcrun"):
            tool = selected / "usr/bin" / name
            tool.write_text("fixture only")
            tool.chmod(0o700)
        issue = self.selected_tools_issue(selected)
        self.assertIn("Software Update", issue)
        self.assertIn("SDK", issue)
        self.assertNotIn("Open Installer", issue)
        self.assertNotIn("--reset", issue)

    def test_temporary_storage_and_shell_errors_never_offer_to_install_tools(self):
        for status, remedy in [("3", "free space and write access"), ("1", "check couldn’t run")]:
            with self.subTest(status=status):
                error = self.invoke("helper", status, success=False)
                self.assertIn(remedy, error)
                self.assertIn("fixture probe", error)
                self.assertIn("Retry", error)
                self.assertNotIn("Command Line Tools", error)
                self.assertNotIn("Xcode", error)
        self.assertIn("fixture download failed", self.invoke("helper", "0", success=False))

    def test_wrong_helper_checksum_never_reaches_compiler(self):
        self.assertIn("expected file", self.invoke("helper", "checksum", success=False))

    def test_linked_destination_is_preserved(self):
        self.fixture()
        self.destination.parent.mkdir(parents=True)
        self.destination.symlink_to(self.original, target_is_directory=True)
        self.invoke("install", "ok", success=False)
        self.assertTrue(self.destination.is_symlink())
        self.assertEqual((self.original / "Contents/MacOS/Final Cut Pro").read_bytes(), self.stock.read_bytes())

    def test_request_is_only_a_request(self):
        self.assertIn("Installation requested", self.invoke("request", "0"))
        self.assertIn("couldn’t start", self.invoke("request", "1"))
        self.assertIn("Command Line Tools", self.invoke("helper", "10", success=False))
