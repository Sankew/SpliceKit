"""Exercise the real installer control flow without running a system installer."""
import os
from pathlib import Path
import pty
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
MIXER = Path("Plugins/RolesBasedMixer/tools/install.sh")
TOOLKIT = Path("Plugins/EditorToolkit/install.sh")
CHECK = Path("Scripts/developer-tools.sh")


@unittest.skipUnless(sys.platform == "darwin", "macOS shell installers")
class InstallerToolsTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="SpliceKit tools ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.events = self.root / "calls"
        self.env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(self.root),
                        TMPDIR=str(self.root), EVENTS=str(self.events))
        # Only the disposable copies can call the fixtures. Never issue an
        # installer request on the host, even if it happens to have no CLT.
        for path in (CHECK, MIXER, TOOLKIT):
            script = (ROOT / path).read_text()
            for name in ("xcode-select", "xcrun"):
                # Replace command invocations, keeping the selected provider's
                # file check for "$selected/usr/bin/xcrun" intact.
                script = script.replace("/usr/bin/" + name + " ", '"$HOME/' + name + '" ')
                self.assertNotIn("/usr/bin/" + name, script.replace("$selected/usr/bin/xcrun", ""))
            self.write(path, script)
        self.write("xcode-select", """#!/bin/bash
echo "select $*" >> "$EVENTS"
case "$1" in
    --print-path) [ -n "$DEV" ] || exit 1; echo "$DEV" ;;
    --install) exit "$INSTALL_RESULT" ;;
    *) exit 64 ;;
esac
""")
        self.write("xcrun", """#!/bin/bash
echo "xcrun $*" >> "$EVENTS"
case " $* " in
    *" clang "*)
        if [ -n "$CLANG_ERROR" ]; then echo "$CLANG_ERROR" >&2; exit 1; fi
        while [ "$1" != -o ]; do shift || exit 2; done
        touch "$2" ;;
    *" nm "*) [ -z "$NM_ERROR" ] || exit 1 ;;
    *) exit 64 ;;
esac
""")
        plugin = Path("Plugins/EditorToolkit/plugins/flip")
        shutil.copytree(ROOT / plugin, self.root / plugin)

    def write(self, path, contents):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(contents)
        target.chmod(0o755)

    def developer(self, xcode=False):
        dev = self.root / ("My Xcode.app/Contents/Developer" if xcode else "CommandLineTools")
        self.env["DEV"] = str(dev)
        tools = dev / "Toolchains/XcodeDefault.xctoolchain" if xcode else dev
        self.write(tools / "usr/bin/clang", "#!/bin/bash\nexit 64\n")
        self.write(dev / "usr/bin/xcrun", "#!/bin/bash\nexit 64\n")

    def run_script(self, path, *args, answer=None):
        command = ["/bin/bash", self.root / path, *args]
        if answer is None:
            result = subprocess.run(command, env=self.env, stdin=subprocess.DEVNULL,
                                    capture_output=True, text=True, timeout=10)
            return result.returncode, result.stdout + result.stderr
        master, slave = pty.openpty()
        try:
            with subprocess.Popen(command, env=self.env, stdin=slave, stderr=slave,
                                  stdout=subprocess.PIPE) as process:
                os.write(master, (answer + "\n").encode())
                try:
                    stdout, _ = process.communicate(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    raise
                return process.returncode, (stdout + os.read(master, 8192)).decode()
        finally:
            os.close(slave)
            os.close(master)

    def calls(self):
        return self.events.read_text() if self.events.exists() else ""

    def test_clt_mixer_checks_compiler_and_nm_without_installing(self):
        self.developer()
        status, output = self.run_script(MIXER, "--check-tools")
        self.assertEqual(status, 0, output)
        self.assertIn("Developer tools ready", output)
        self.assertIn("clang -arch arm64", self.calls())
        self.assertIn("nm -gU", self.calls())
        self.assertNotIn("--install", self.calls())
        self.assertFalse((self.root / "Plugins/RolesBasedMixer/build").exists())

    def test_xcode_toolkit_and_patcher_do_not_require_nm(self):
        self.developer(xcode=True)
        self.env["NM_ERROR"] = "yes"
        for command in [(TOOLKIT, "--check-tools"), (CHECK, "patcher")]:
            status, output = self.run_script(*command)
            self.assertEqual(status, 0, output)
        self.assertIn("My Xcode.app", output)
        self.assertNotIn("nm -gU", self.calls())
        self.assertNotIn("--install", self.calls())

    def test_broken_selection_never_invokes_a_stub(self):
        self.env["DEV"] = str(self.root)
        status, output = self.run_script(MIXER, "build")
        self.assertNotEqual(status, 0)
        self.assertIn("Locations", output)
        self.assertEqual(self.calls(), "select --print-path\n")

    def test_patcher_distinguishes_absent_selection_from_unknown_directory(self):
        status, output = self.run_script(CHECK, "patcher", "install", answer="y")
        self.assertEqual(status, 10, output)
        self.assertNotIn("[y/N]", output)
        self.env["DEV"] = str(self.root / "gone")
        status, output = self.run_script(CHECK, "patcher")
        self.assertEqual(status, 2, output)
        self.assertIn(self.env["DEV"], output)
        self.assertNotIn("--install", self.calls())
        self.assertNotIn("xcrun", self.calls())

    def test_stale_and_empty_clt_directories_offer_installation_without_an_implicit_request(self):
        directory = self.root / "CommandLineTools"
        self.env["DEV"] = str(directory) + "/"
        for exists in (False, True):
            if exists:
                directory.mkdir()
            for command, expected in [((CHECK, "patcher"), 10), ((MIXER, "--check-tools"), 1),
                                      ((TOOLKIT, "--check-tools"), 1)]:
                with self.subTest(directory=exists, command=command):
                    status, output = self.run_script(*command, answer="yes")
                    self.assertEqual(status, expected, output)
                    self.assertIn("xcode-select --install", output)
                    self.assertNotIn("[y/N]", output)
                    self.assertNotIn("Open Xcode", output)
        self.assertNotIn("--install", self.calls())
        self.assertNotIn("xcrun", self.calls())

    def test_incomplete_clt_decline_request_cancel_and_retry(self):
        directory = self.root / "CommandLineTools"
        directory.mkdir()
        self.env.update(DEV=str(directory), INSTALL_RESULT="0")
        status, output = self.run_script(MIXER, "build", answer="n")
        self.assertEqual(status, 1, output)
        self.assertIn("[y/N]", output)
        self.assertNotIn("--install", self.calls())
        status, output = self.run_script(TOOLKIT, "flip", answer="y")
        self.assertEqual(status, 1, output)
        self.assertIn("Installation requested", output)
        self.assertIn("Done", output)
        self.assertEqual(self.run_script(TOOLKIT, "flip", answer="n")[0], 1)
        self.assertEqual(self.calls().count("--install"), 1)
        self.assertNotIn("xcrun", self.calls())
        self.developer()
        self.assertEqual(self.run_script(MIXER, "--check-tools")[0], 0)
        self.assertEqual(self.run_script(CHECK, "patcher")[0], 0)

    def test_clt_missing_dispatcher_and_broken_sdk_have_different_recovery_paths(self):
        self.developer()
        self.env["CLANG_ERROR"] = "fixture compiler unavailable"
        status, output = self.run_script(MIXER, "build", answer="y")
        self.assertEqual(status, 2, output)
        self.assertIn("SDK", output)
        self.assertNotIn("[y/N]", output)
        self.assertEqual(self.run_script(CHECK, "patcher")[0], 2)
        (Path(self.env["DEV"]) / "usr/bin/xcrun").unlink()
        status, output = self.run_script(MIXER, "build", answer="n")
        self.assertEqual(status, 1, output)
        self.assertIn("[y/N]", output)
        self.assertEqual(self.run_script(CHECK, "patcher")[0], 10)
        self.assertNotIn("--install", self.calls())
        del self.env["CLANG_ERROR"]
        self.assertEqual(self.run_script(CHECK, "patcher")[0], 0)

    def test_deleted_xcode_selection_never_installs_or_resets_and_can_be_retried(self):
        self.env["DEV"] = str(self.root / "My Xcode.app/Contents/Developer")
        for command in [(MIXER, "build"), (TOOLKIT, "flip"), (CHECK, "patcher")]:
            status, output = self.run_script(*command, answer="yes")
            self.assertEqual(status, 4, output)
            self.assertIn(self.env["DEV"], output)
            if command[0] != CHECK:
                self.assertIn("Locations", output)
                self.assertIn("--reset", output)
            self.assertNotIn("[y/N]", output)
            self.assertNotIn("--install", output)
        self.assertEqual(self.calls(), "select --print-path\n" * 3)
        self.developer(xcode=True)
        self.assertEqual(self.run_script(CHECK, "patcher")[0], 0)

    def test_temporary_directory_failure_reports_storage_then_retries(self):
        self.developer()
        blocked = self.root / "not a directory"
        blocked.write_text("keep")
        self.env["TMPDIR"] = str(blocked)
        for command in [(CHECK, "patcher"), (MIXER, "--check-tools"), (TOOLKIT, "--check-tools")]:
            with self.subTest(command=command):
                status, output = self.run_script(*command)
                self.assertEqual(status, 3, output)
                self.assertIn(str(blocked), output)
                self.assertIn("free space and write access", output)
                self.assertIn("mktemp", output)
                self.assertNotIn("--install", output)
        self.assertEqual(blocked.read_text(), "keep")
        self.assertNotIn("xcrun", self.calls())
        self.assertNotIn("--install", self.calls())
        self.env["TMPDIR"] = str(self.root)
        self.assertEqual(self.run_script(CHECK, "patcher")[0], 0)

    def test_scratch_source_write_failure_does_not_prompt_or_reach_compiler(self):
        self.developer(xcode=True)
        self.write("bin/mktemp", """#!/bin/bash
mkdir -p "$HOME/private scratch/check.m" || exit 1
printf '%s\\n' "$HOME/private scratch"
""")
        self.env["PATH"] = str(self.root / "bin") + ":" + self.env["PATH"]
        status, output = self.run_script(MIXER, "build", answer="yes")
        self.assertEqual(status, 3, output)
        self.assertIn("check.m", output)
        self.assertIn("free space and write access", output)
        self.assertNotIn("--install", self.calls())
        self.assertNotIn("xcrun", self.calls())
        self.assertFalse((self.root / "private scratch").exists())
        (self.root / "bin/mktemp").unlink()
        self.assertEqual(self.run_script(MIXER, "--check-tools")[0], 0)

    def test_broken_compiler_or_sdk_with_license_message(self):
        self.developer(xcode=True)
        self.env["CLANG_ERROR"] = "Review the Xcode license"
        status, output = self.run_script(TOOLKIT, "flip")
        self.assertNotEqual(status, 0)
        self.assertIn("license", output)
        self.assertIn("Software Update", output)
        self.assertNotIn("--install", self.calls())
        self.assertFalse((self.root / "Plugins/EditorToolkit/build").exists())

    def test_missing_nm_stops_before_mixer_build(self):
        self.developer()
        self.env["NM_ERROR"] = "yes"
        self.assertNotEqual(self.run_script(MIXER, "build")[0], 0)
        self.assertFalse((self.root / "Plugins/RolesBasedMixer/build").exists())

    def test_noninteractive_users_get_manual_help_without_prompt(self):
        for command in [(MIXER, "build"), (TOOLKIT, "flip"), (CHECK, "patcher")]:
            status, output = self.run_script(*command)
            self.assertNotEqual(status, 0)
            self.assertIn("xcode-select", output)
            self.assertNotIn("[y/N]", output)
        self.assertNotIn("--install", self.calls())
        self.assertNotIn("xcrun", self.calls())

    def test_decline_leaves_mixer_untouched(self):
        status, output = self.run_script(MIXER, "build", answer="")
        self.assertNotEqual(status, 0)
        self.assertIn("[y/N]", output)
        self.assertNotIn("--install", self.calls())

    def test_request_pending_cancel_then_retry_with_installed_tools(self):
        self.env["INSTALL_RESULT"] = "0"
        status, output = self.run_script(MIXER, "build", answer="y")
        self.assertNotEqual(status, 0)
        self.assertIn("Installation requested", output)
        self.assertIn("Done", output)
        self.assertNotEqual(self.run_script(MIXER, "build", answer="n")[0], 0)
        self.assertFalse((self.root / "Plugins/RolesBasedMixer/build").exists())
        self.developer()
        self.assertEqual(self.run_script(MIXER, "--check-tools")[0], 0)
        self.assertEqual(self.calls().count("--install"), 1)

    def test_unavailable_installer_never_reports_success(self):
        self.env["INSTALL_RESULT"] = "1"
        status, output = self.run_script(TOOLKIT, "flip", answer="yes")
        self.assertNotEqual(status, 0)
        self.assertIn("couldn’t start", output)
        self.assertNotIn("Installation requested", output)
        self.assertIn("developer.apple.com", output)
        self.assertEqual(self.calls().count("--install"), 1)

    def test_list_help_and_uninstall_do_not_probe_developer_tools(self):
        for args in [("--list",), ("--help",), ("--uninstall", "flip")]:
            status, output = self.run_script(TOOLKIT, *args)
            self.assertEqual(status, 0, output)
            if len(args) == 1:
                self.assertIn("Horizontal and vertical", output)
        self.assertEqual(self.calls(), "")

    def toolkit_destination(self):
        self.developer()
        self.env["PATH"] = str(self.root / "bin") + ":" + self.env["PATH"]
        self.write("bin/codesign", """#!/bin/bash
printf 'new binary' > "$4"
""")
        self.write("bin/cp", """#!/bin/bash
case "$FAIL:$1" in
    binary-copy:*/build/flip/Flip.dylib|manifest-copy:*/build/flip/plugin.json)
        printf 'partial' > "$2"
        exit 1 ;;
esac
exec /bin/cp "$@"
""")
        self.write("bin/mv", """#!/bin/bash
case "$FAIL:$2" in
    binary-move:*/Flip.dylib|manifest-move:*/plugin.json|rollback:*/plugin.json|rollback:*/previous)
        exit 1 ;;
esac
exec /bin/mv "$@"
""")
        folder = self.root / "Library/Application Support/SpliceKit/plugins/flip"
        (folder / "data").mkdir(parents=True)
        (folder / "data/settings").write_text("keep me")
        return folder

    def test_toolkit_stages_both_files_and_restores_the_previous_pair(self):
        folder = self.toolkit_destination()
        binary = folder / "Flip.dylib"
        manifest = folder / "plugin.json"
        binary.write_text("old binary")
        manifest.write_text("old manifest")
        for failure in ("binary-copy", "manifest-copy", "binary-move", "manifest-move"):
            with self.subTest(failure=failure):
                self.env["FAIL"] = failure
                status, output = self.run_script(TOOLKIT, "flip")
                self.assertNotEqual(status, 0, output)
                self.assertNotIn("installed ->", output)
                self.assertNotIn("Done.", output)
                self.assertEqual(binary.read_text(), "old binary")
                self.assertEqual(manifest.read_text(), "old manifest")
                self.assertEqual((folder / "data/settings").read_text(), "keep me")
                self.assertFalse(list(folder.glob(".install.*")))
        self.env["FAIL"] = ""
        status, output = self.run_script(TOOLKIT, "flip")
        self.assertEqual(status, 0, output)
        self.assertIn("installed ->", output)
        self.assertEqual(binary.read_text(), "new binary")
        self.assertEqual(manifest.read_bytes(), (ROOT / TOOLKIT.parent / "plugins/flip/plugin.json").read_bytes())
        self.assertEqual((folder / "data/settings").read_text(), "keep me")
        self.assertFalse(list(folder.glob(".install.*")))
        self.assertNotIn("--install", self.calls())

    def test_toolkit_failed_first_install_and_failed_rollback(self):
        folder = self.toolkit_destination()
        self.env["FAIL"] = "manifest-move"
        status, output = self.run_script(TOOLKIT, "flip")
        self.assertNotEqual(status, 0, output)
        self.assertFalse((folder / "Flip.dylib").exists())
        self.assertFalse((folder / "plugin.json").exists())
        (folder / "Flip.dylib").write_text("old binary")
        (folder / "plugin.json").write_text("old manifest")
        self.env["FAIL"] = "rollback"
        status, output = self.run_script(TOOLKIT, "flip")
        self.assertNotEqual(status, 0, output)
        self.assertNotIn("installed ->", output)
        recovery, = folder.glob(".install.*")
        self.assertIn(str(recovery), output)
        self.assertEqual((recovery / "previous").read_text(), "old binary")
        self.assertEqual((folder / "plugin.json").read_text(), "old manifest")
        self.assertEqual((folder / "data/settings").read_text(), "keep me")
