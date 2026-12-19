"""Exercise the source installer with disposable files and stand-in tools."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SOURCE = Path(__file__).resolve().parents[1]
PLUGIN = "com.innerparakeet.rolebus"


class MixerInstaller(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory(prefix="installer fixture ")
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.home = self.root / "Home"
        self.dest = self.home / "Library/Application Support/SpliceKit/plugins" / PLUGIN
        self.pending = self.dest / ".RoleBus-install-pending"
        source = self.root / "Plugins/RolesBasedMixer"
        self.source = source
        (source / "tools").mkdir(parents=True)
        (source / "manual/img").mkdir(parents=True)
        (source / "manual/img/overview.jpg").write_bytes(b"new picture")
        (source / "manual/index.html").write_text("manual")
        for name in ("README.md", "plugin-release.json"):
            shutil.copyfile(SOURCE / name, source / name)
        self.script = source / "tools/install.sh"
        script = (SOURCE / "tools/install.sh").read_text()
        self.assertIn("/usr/bin/xcrun --sdk macosx clang", script)
        if sys.platform != "darwin":
            # Use Apple's real plist reader on macOS and keep the disposable
            # shell fixtures usable on systems without that utility.
            (self.root / "field.py").write_text(
                "import json, sys\n"
                "with open(sys.argv[-1]) as source: value = json.load(source)\n"
                "for key in sys.argv[2].split('.'): value = value[key]\n"
                "print(value)\n")
            script = script.replace("/usr/bin/plutil", '"$PYTHON" "$HOME/../field.py"')
        self.script.write_text(script.replace("/usr/bin/xcrun", "xcrun"))
        self.shared = self.root / "Scripts/developer-tools.sh"
        self.shared.parent.mkdir()
        self.shared.write_text('[[ "$1" == mixer ]] || exit 1\n')
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.stub("codesign", '[[ "$4" == build/release/RoleBus.dylib ]]')
        self.stub("pgrep", '''printf '%s\\n' "$@" > "$HOME/pgrep.args"
echo check >> "$HOME/pgrep.count"
if [[ -n "$LATE_AT" && $(wc -l < "$HOME/pgrep.count") -eq "$LATE_AT" ]]; then exit "$LATE_STATUS"; fi
exit "$PGREP_RESULT"''')
        self.stub("xcrun", '''case "$3" in
  clang) [[ "$4 $5 $6" == "-arch arm64 -mmacosx-version-min=14.0" ]] || exit 1
         echo candidate > build/release/RoleBus.dylib ;;
  nm) echo SpliceKitPlugin_init ;;
  *) exit 1 ;;
esac''')
        self.home.mkdir()

    def stub(self, command, body):
        tool = self.bin / command
        tool.write_text("#!/bin/bash\n" + body + "\n")
        tool.chmod(0o700)

    def invoke(self, *args, running=False, **controls):
        for command in ("cp", "mv", "pgrep"):
            (self.home / (command + ".count")).unlink(missing_ok=True)
        return subprocess.run(
            ["/bin/bash", str(self.script), *args], cwd=self.root,
            env={"HOME": str(self.home), "PATH": f"{self.bin}:/bin:/usr/bin", "PYTHON": sys.executable,
                 "PGREP_RESULT": "0" if running else "1", **controls},
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
            timeout=15,
        )

    def prior_install(self, *, first=False):
        self.dest.mkdir(parents=True)
        self.unrelated = {
            self.home / "Example.fcpbundle/__RoleBus/mix.plist": b"saved settings",
            self.home / "Library/Application Support/RoleBus/BusSilence.m4a": b"silent media",
            self.dest / "data/personal settings": b"custom state",
            self.dest / ".local": b"unrelated",
        }
        for path, data in self.unrelated.items():
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        if not first:
            (self.dest / "RoleBus.dylib").write_bytes(b"old binary")
            (self.dest / "plugin.json").write_bytes(b'{"version":"1.0"}')
            (self.dest / "README.md").write_bytes(b"old notes")
            (self.dest / "manual/img").mkdir(parents=True)
            (self.dest / "manual/index.html").write_bytes(b"old help")
            (self.dest / "manual/img/old.jpg").write_bytes(b"old picture")
        return self.snapshot()

    def snapshot(self, *, include_pending=True):
        for path, data in self.unrelated.items():
            self.assertEqual(path.read_bytes(), data, path)
        return {p.relative_to(self.dest): None if p.is_dir() else p.read_bytes()
                for p in self.dest.rglob("*")
                if include_pending or (p != self.pending and self.pending not in p.parents)}

    def assert_updated(self):
        self.snapshot()
        self.assertEqual((self.dest / "RoleBus.dylib").read_bytes(), b"candidate\n")
        for installed, source in [("plugin.json", "plugin-release.json"), ("README.md", "README.md"),
                                  ("manual/index.html", "manual/index.html"),
                                  ("manual/img/overview.jpg", "manual/img/overview.jpg")]:
            self.assertEqual((self.dest / installed).read_bytes(), (self.source / source).read_bytes())

    def retry(self):
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("installed in ", result.stdout)
        self.assertFalse(self.pending.exists())
        self.assert_updated()

    def inject_changes(self):
        # Faults can precede a copy or rename or follow a successful syscall.
        # All commands operate on this test's disposable HOME and checkout.
        for command in ("cp", "mv"):
            self.stub(command, f'command={command}\n' + r'''
counter="$HOME/$command.count"
echo step >> "$counter"
step="$command-$(( $(wc -l < "$counter") ))"
if [[ "$step" == "$FAIL" || "$step" == "$FAIL_ROLLBACK" ]]; then
    echo "fault $step" >&2
    exit 73
fi
"/bin/$command" "$@" || exit $?
if [[ "$step" == "$FAIL_AFTER" ]]; then
    echo "fault $step" >&2
    exit 74
fi
''')

    def check_failures(self, command, count, *, first=False):
        before = self.prior_install(first=first)
        self.inject_changes()
        for index in range(1, count + 1):
            step = f"{command}-{index}"
            for when in ("FAIL", "FAIL_AFTER"):
                with self.subTest(step=step, when=when):
                    result = self.invoke(**{when: step})
                    self.assertIn(f"fault {step}", result.stdout)
                    self.assertNotEqual(result.returncode, 0, result.stdout)
                    self.assertNotIn("installed in ", result.stdout)
                    self.assertEqual(self.snapshot(), before)
        self.retry()

    def test_missing_manual_or_linked_picture_refuses_before_install_and_update(self):
        manual = self.source / "manual"
        manual.rename(self.root / "saved help")
        self.assertEqual(self.invoke("build").returncode, 0)
        result = self.invoke()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("manual/index.html", result.stdout)
        self.assertFalse(self.dest.exists())
        before = self.prior_install()
        for problem in ("manual", "index", "picture"):
            with self.subTest(problem=problem):
                if problem == "index":
                    (self.root / "saved help").rename(manual)
                    (manual / "index.html").unlink()
                if problem == "picture":
                    (manual / "index.html").write_text('<a href="img/missing.jpg">help</a>')
                result = self.invoke()
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertNotIn("installed in ", result.stdout)
                self.assertEqual(self.snapshot(), before)
        (manual / "index.html").write_text('<a href="img/overview.jpg">help</a>')
        self.retry()

    def test_missing_notes_or_invalid_manifest_fails_before_any_change(self):
        before = self.prior_install()
        for name, bad in (("README.md", b""), ("plugin-release.json", b"invalid"),
                          ("plugin-release.json", b'{"id":"another.plugin"}')):
            with self.subTest(source=name, contents=bad):
                (self.source / name).write_bytes(bad)
                result = self.invoke()
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertEqual(self.snapshot(), before)
                shutil.copyfile(SOURCE / name, self.source / name)
        self.retry()

    def test_each_staging_and_backup_copy_failure_preserves_prior_files(self):
        self.check_failures("cp", 7)  # Four payload entries and three regular-file backups.

    def test_each_upgrade_move_failure_restores_previous_files(self):
        self.check_failures("mv", 5)  # Two manual moves and three file replacements.

    def test_each_first_install_move_failure_removes_only_new_entries(self):
        self.check_failures("mv", 4, first=True)

    def test_interrupted_first_install_removes_the_new_empty_folder_and_can_retry(self):
        self.inject_changes()
        result = self.invoke(FAIL_AFTER="mv-3")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("fault mv-3", result.stdout)
        self.assertFalse(self.dest.exists())
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertTrue((self.dest / "plugin.json").is_file())
        self.assertFalse(self.pending.exists())

    def test_failed_final_verification_restores_the_complete_previous_set(self):
        before = self.prior_install()
        self.stub("diff", r'''
if [[ "$3" == "$HOME/"*/manual && "$3" != */incoming/manual && ! -e "$HOME/failed" ]]; then
    touch "$HOME/failed"
    exit 1
fi
exec /usr/bin/diff "$@"
''')
        result = self.invoke()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("Restored the previous files", result.stdout)
        self.assertEqual(self.snapshot(), before)
        self.retry()

    def test_late_process_match_or_lookup_failure_stops_upgrade(self):
        before = self.prior_install()
        for boundary in ("2", "3"):
            for status in ("0", "2"):
                with self.subTest(boundary=boundary, status=status):
                    result = self.invoke(LATE_AT=boundary, LATE_STATUS=status)
                    self.assertEqual(result.returncode, 2, result.stdout)
                    self.assertNotIn("installed in ", result.stdout)
                    self.assertEqual(self.snapshot(), before)
        self.retry()

    def test_failed_reverse_move_keeps_original_and_blocks_unattended_retry(self):
        self.prior_install()
        self.inject_changes()
        result = self.invoke(FAIL="mv-5", FAIL_ROLLBACK="mv-6")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("Keep the recovery folder", result.stdout)
        self.assertIn(str(self.pending), result.stdout)
        self.assertEqual((self.pending / "previous/RoleBus.dylib").read_bytes(), b"old binary")
        self.assertEqual((self.dest / "RoleBus.dylib").read_bytes(), b"candidate\n")
        self.assertEqual((self.dest / "manual/index.html").read_bytes(), b"old help")
        recovery = self.snapshot()
        self.assertNotEqual(self.invoke().returncode, 0)
        self.assertEqual(self.snapshot(), recovery)

    def test_failed_cleanup_after_rollback_preserves_old_files(self):
        before = self.prior_install()
        self.inject_changes()
        self.stub("rm", "exit 1")
        result = self.invoke(FAIL="mv-5")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(str(self.pending), result.stdout)
        self.assertNotIn("installed in ", result.stdout)
        self.assertEqual(self.snapshot(include_pending=False), before)
        self.assertTrue(self.pending.is_dir())

    def test_failed_cleanup_after_verification_keeps_consistent_new_set(self):
        self.prior_install()
        self.stub("rm", "exit 1")
        result = self.invoke()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("cleanup failed", result.stdout)
        self.assertNotIn("installed in ", result.stdout)
        self.assert_updated()
        self.assertEqual((self.pending / "previous/RoleBus.dylib").read_bytes(), b"old binary")
        self.assertEqual((self.pending / "previous/manual/index.html").read_bytes(), b"old help")

    def test_linked_manual_does_not_modify_an_outside_directory(self):
        self.prior_install()
        manual = self.dest / "manual"
        outside = self.root / "outside"
        manual.rename(outside)
        manual.symlink_to(outside, target_is_directory=True)
        before = self.snapshot()
        result = self.invoke()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.snapshot(), before)
        self.assertTrue(manual.is_symlink())
        self.assertEqual((outside / "index.html").read_bytes(), b"old help")

    def test_missing_parent_script_points_to_matching_full_source(self):
        self.shared.unlink()
        result = self.invoke()
        self.assertEqual(result.returncode, 1)
        self.assertIn("../../Scripts/developer-tools.sh", result.stdout)
        self.assertIn("/refs/tags/4.1.0-build-3.zip", result.stdout)
        self.assertFalse(self.dest.exists())

    def test_build_only_never_installs(self):
        result = self.invoke("build", running=True)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertFalse(self.dest.exists())
        self.assertFalse((self.home / "pgrep.args").exists())

    def test_build_only_does_not_need_a_working_process_probe(self):
        self.dest.mkdir(parents=True)
        binary = self.dest / "RoleBus.dylib"
        binary.write_bytes(b"loaded")
        result = self.invoke("build", PGREP_RESULT="2")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertFalse((self.home / "pgrep.args").exists())
        self.assertEqual(binary.read_bytes(), b"loaded")

    def check_unavailable_probe(self, status):
        self.dest.mkdir(parents=True)
        binary = self.dest / "RoleBus.dylib"
        manifest = self.dest / "plugin.json"
        binary.write_bytes(b"old binary")
        manifest.write_bytes(b"old manifest")
        result = self.invoke(PGREP_RESULT=str(status))
        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertIn(f"pgrep status {status}", result.stdout)
        self.assertIn("retry", result.stdout)
        self.assertNotIn("installed in ", result.stdout)
        self.assertEqual(binary.read_bytes(), b"old binary")
        self.assertEqual(manifest.read_bytes(), b"old manifest")

    def test_failed_process_probe_prevents_upgrade_then_allows_retry(self):
        self.check_unavailable_probe(2)
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual((self.dest / "RoleBus.dylib").read_bytes(), b"candidate\n")

    def test_unavailable_process_probe_prevents_upgrade(self):
        script = self.script.read_text()
        self.assertIn("pgrep -x", script)
        self.script.write_text(script.replace("pgrep -x", '"$HOME/missing-pgrep" -x'))
        self.check_unavailable_probe(127)

    def test_running_check_distinguishes_first_install_and_loaded_replacement(self):
        first = self.invoke(running=True)
        self.assertEqual(first.returncode, 0, first.stdout)
        self.assertEqual((self.home / "pgrep.args").read_text().splitlines(), ["-x", "Final Cut Pro"])
        binary = self.dest / "RoleBus.dylib"
        binary.write_text("loaded")
        manifest = self.dest / "plugin.json"
        manifest.write_bytes(b"old manifest")
        refused = self.invoke(running=True)
        self.assertEqual(refused.returncode, 2, refused.stdout)
        self.assertEqual(binary.read_text(), "loaded")
        self.assertEqual(manifest.read_bytes(), b"old manifest")
        self.assertNotIn("installed in ", refused.stdout)

    def test_quit_update_keeps_id_api_and_existing_settings(self):
        self.dest.mkdir(parents=True)
        (self.dest / "RoleBus.dylib").write_text("old")
        (self.dest / "plugin.json").write_text('{"version":"1.0"}')
        settings = self.home / "Example.fcpbundle/__RoleBus/mix.plist"
        settings.parent.mkdir(parents=True)
        settings.write_text("saved mix")
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stdout)
        manifest = json.loads((self.dest / "plugin.json").read_text())
        self.assertEqual((manifest["id"], manifest["apiVersion"], manifest["version"]), (PLUGIN, 1, "1.1"))
        self.assertEqual((self.dest / manifest["entry"]["native"]).read_text().strip(), "candidate")
        self.assertIn("Role Bus 1.1", result.stdout)
        self.assertEqual((self.dest / "manual/index.html").read_text(), "manual")
        self.assertEqual((self.dest / "README.md").read_bytes(), (SOURCE / "README.md").read_bytes())
        self.assertEqual(settings.read_text(), "saved mix")


if __name__ == "__main__":
    unittest.main()
