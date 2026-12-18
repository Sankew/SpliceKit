"""Run synthetic menu checks on macOS, plus the installed FCP resource matrix if available."""
import os
import platform
import subprocess
import tempfile
import unittest
from pathlib import Path

FCP = Path(os.environ.get("FCP_APP", "/Applications/Final Cut Pro.app"))


@unittest.skipUnless(platform.system() == "Darwin", "NSMenu requires macOS")
class MenuResolverTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory(prefix="splicekit-menu-")
        cls.addClassCleanup(temp.cleanup)
        cls.binary = Path(temp.name) / "menu-resolver"
        subprocess.run([
            "clang", "-fobjc-arc", "-framework", "AppKit", "-o", cls.binary,
            Path(__file__).with_name("menu_resolver.m"),
        ], check=True)

    def test_matching(self):
        subprocess.run([self.binary], check=True)

    @unittest.skipUnless(FCP.exists(), "Set FCP_APP to test installed Final Cut Pro resources")
    def test_localizations(self):
        for locale in ("en", "zh_CN", "zh_TW", "ja", "ko", "de", "es", "fr", "it", "pt_BR"):
            with self.subTest(locale=locale):
                subprocess.run([
                    self.binary, FCP, locale,
                ], check=True)
