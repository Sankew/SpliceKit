"""Compile the shipping Smooth Scroll sources and turn them off mid-use."""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


@unittest.skipUnless(sys.platform == "darwin", "AppKit requires macOS")
class SmoothScrollTests(unittest.TestCase):
    def test_turning_it_off_hands_the_timeline_back(self):
        with tempfile.TemporaryDirectory(prefix="splicekit-scroll-test-") as directory:
            binary = Path(directory) / "smooth-scroll"
            subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fmodules", "-fmodules-cache-path=" + directory,
                            "-mmacosx-version-min=14.0", "-Wl,-dead_strip", "-undefined", "dynamic_lookup",
                            Path(__file__).with_name("smooth_scroll.m"), "-o", binary], check=True, timeout=120)
            result = subprocess.run([binary], capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
