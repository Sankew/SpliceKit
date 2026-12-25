"""Compile the shipping LiveCam renderer and run its mask feedback loop."""
import platform
import subprocess
import tempfile
import unittest
from pathlib import Path


@unittest.skipUnless(platform.system() == "Darwin", "Core Image requires macOS")
class LiveCamMaskHistoryTests(unittest.TestCase):
    def test_mask_feedback_is_bounded_and_repeats_are_reused(self):
        with tempfile.TemporaryDirectory(prefix="splicekit-livecam-test-") as directory:
            binary = Path(directory) / "livecam-mask-history"
            subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fmodules", "-fmodules-cache-path=" + directory,
                            "-Wno-deprecated-declarations", "-mmacosx-version-min=14.0",
                            "-Wl,-dead_strip", "-undefined", "dynamic_lookup",
                            Path(__file__).with_name("livecam_mask_history.m"), "-o", binary], check=True, timeout=120)
            result = subprocess.run([binary], capture_output=True, text=True, timeout=90)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
