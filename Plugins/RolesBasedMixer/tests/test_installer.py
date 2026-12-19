"""Exercise the source installer with disposable files and stand-in tools."""
import json
from pathlib import Path
import shutil
import subprocess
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
        source = self.root / "Plugins/RolesBasedMixer"
        (source / "tools").mkdir(parents=True)
        (source / "manual").mkdir()
        (source / "manual/index.html").write_text("manual")
        for name in ("README.md", "plugin-release.json"):
            shutil.copyfile(SOURCE / name, source / name)
        self.script = source / "tools/install.sh"
        script = (SOURCE / "tools/install.sh").read_text()
        self.assertIn("/usr/bin/xcrun --sdk macosx clang", script)
        self.script.write_text(script.replace("/usr/bin/xcrun", "xcrun"))
        self.shared = self.root / "Scripts/developer-tools.sh"
        self.shared.parent.mkdir()
        self.shared.write_text('[[ "$1" == mixer ]] || exit 1\n')
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.stub("codesign", '[[ "$4" == build/release/RoleBus.dylib ]]')
        self.stub("pgrep", '''printf '%s\\n' "$@" > "$HOME/pgrep.args"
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
        return subprocess.run(
            ["/bin/bash", str(self.script), *args], cwd=self.root,
            env={"HOME": str(self.home), "PATH": f"{self.bin}:/bin:/usr/bin",
                 "PGREP_RESULT": "0" if running else "1", **controls},
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
            timeout=15,
        )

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
