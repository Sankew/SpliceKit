"""Check developer framework metadata without deploying or compiling anything."""
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


@unittest.skipUnless(sys.platform == "darwin", "uses Apple's plutil")
class FrameworkMetadataTests(unittest.TestCase):
    def test_build_only_change_is_visible_to_the_patcher(self):
        with tempfile.TemporaryDirectory(prefix="SpliceKit metadata ") as directory:
            root = Path(directory)
            makefile = Path(__file__).resolve().parents[1] / "Scripts/Makefile"
            (root / "Scripts").mkdir()
            shutil.copyfile(makefile, root / "Scripts/Makefile")
            target = "build/SpliceKit-Info.plist"

            def generate(build):
                return subprocess.run(
                    ["/usr/bin/make", "-f", "Scripts/Makefile", "MARKETING_VERSION=1.2.3",
                     f"CURRENT_PROJECT_VERSION={build}", target],
                    cwd=root, capture_output=True, text=True, timeout=10,
                )

            for build in ("7", "8"):
                result = generate(build)
                self.assertEqual(result.returncode, 0, result.stderr)
                info = plistlib.loads((root / target).read_bytes())
                self.assertEqual(info["CFBundleShortVersionString"], "1.2.3")
                self.assertEqual(info["CFBundleVersion"], build)
                self.assertEqual(info["CFBundleExecutable"], "SpliceKit")
            self.assertNotEqual(generate("invalid").returncode, 0)
            self.assertEqual(plistlib.loads((root / target).read_bytes()), info)
