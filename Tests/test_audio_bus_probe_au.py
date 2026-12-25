#!/usr/bin/env python3
import ctypes
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[1]
PROBE_DIR = REPO_ROOT / "Tools" / "audio-bus-probe-au"
INFO_PLIST = PROBE_DIR / "Info.plist"
READER = PROBE_DIR / "read_probe.py"


class AudioBusProbeAUTests(unittest.TestCase):
    def test_component_registration_matches_au_effect(self):
        components = plistlib.loads(INFO_PLIST.read_bytes())["AudioComponents"]
        self.assertEqual(len(components), 1)
        component = components[0]
        self.assertEqual(component["type"], "aufx")
        self.assertEqual(component["subtype"], "SkBP")
        self.assertEqual(component["manufacturer"], "SpKt")
        self.assertEqual(component["factoryFunction"], "SpliceKitAudioBusProbeFactory")
        self.assertIn("Analyzer", component["tags"])

    @unittest.skipUnless(sys.platform == "darwin", "Audio Units require macOS")
    def test_built_probe_answers_every_way_a_host_renders(self):
        name = plistlib.loads(INFO_PLIST.read_bytes())["AudioComponents"][0]["factoryFunction"]
        with tempfile.TemporaryDirectory() as tmp:
            library = Path(tmp) / "probe.dylib"
            subprocess.run(["xcrun", "clang", "-dynamiclib", "-fvisibility=hidden", "-Wno-deprecated-declarations",
                            "-framework", "AudioToolbox", "-framework", "CoreFoundation",
                            PROBE_DIR / "SpliceKitAudioBusProbe.c", "-o", library], check=True, timeout=60)
            factory = getattr(ctypes.CDLL(library), name)
            factory.restype = ctypes.POINTER(ctypes.c_void_p * 4)  # Open, Close, Lookup, reserved
            lookup = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_int16)(factory(None).contents[2])
            for host_call, selector in (("render", 0x0E), ("process", 0x14), ("process multiple", 0x15)):
                self.assertTrue(lookup(selector), host_call)
            self.assertFalse(lookup(0x7FF))

    def test_reader_reports_explicit_status_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            status = Path(tmp) / "probe.json"
            status.write_text(
                "{"
                "\"plugin\":\"SpliceKit Audio Bus Probe\","
                "\"instance\":\"unit-test\","
                "\"renderCount\":12,"
                "\"nonSilentRenderCount\":12,"
                "\"avgRenderMs\":0.004"
                "}",
                encoding="utf-8",
            )
            result = subprocess.run(
                ["python3", str(READER), str(status)],
                check=True,
                text=True,
                capture_output=True,
            )
        self.assertIn("statusPath:", result.stdout)
        self.assertIn("instance: unit-test", result.stdout)
        self.assertIn("renderCount: 12", result.stdout)

    def test_reader_reports_invalid_status_without_traceback_or_partial_output(self):
        with tempfile.TemporaryDirectory(prefix="Probe 音 ") as tmp:
            status = Path(tmp) / "status 1.json"
            for payload in (b"{", b"[]", b'{"peak":null}', b'{"renderCount":"bad"}', b"\xff"):
                with self.subTest(payload=payload):
                    status.write_bytes(payload)
                    result = subprocess.run([sys.executable, READER, status], text=True,
                                            capture_output=True, timeout=10)
                    self.assertEqual(result.returncode, 1)
                    self.assertEqual(result.stdout, "")
                    self.assertIn(status.name, result.stderr)
                    self.assertNotIn("Traceback", result.stderr)


if __name__ == "__main__":
    unittest.main()
