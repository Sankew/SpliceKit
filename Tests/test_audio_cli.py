"""Run the standalone analyzers against disposable mono PCM audio on macOS."""
import json
import math
import subprocess
import sys
import tempfile
import unittest
import wave
from array import array
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(sys.platform == "darwin", "Audio helpers require AVFoundation")
class AudioCLITests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory(prefix="SpliceKit 音声 ")
        cls.addClassCleanup(directory.cleanup)
        cls.folder = Path(directory.name)
        for name in ("silence-detector", "beat-detector", "structure-analyzer"):
            subprocess.run(["xcrun", "swiftc", ROOT / "Tools" / f"{name}.swift",
                            "-module-cache-path", cls.folder / "modules", "-o", cls.folder / name],
                           check=True, timeout=120)

        cls.silent = cls.folder / "Été silence.wav"
        cls.music = cls.folder / "Four bars 🎵.wav"
        pulse = array("h", (int(25000 * math.sin(i * 0.2) * math.exp(-i / 400)) for i in range(22050)))
        for path, samples in [(cls.silent, bytes(44100 * 2 * 2)), (cls.music, pulse.tobytes() * 16)]:
            with wave.open(str(path), "wb") as stream:
                stream.setnchannels(1)
                stream.setsampwidth(2)
                stream.setframerate(44100)
                stream.writeframes(samples)

    def invoke(self, name, *args):
        return subprocess.run([self.folder / name, *args], capture_output=True, text=True, timeout=15)

    def test_end_only_limits_analysis_and_includes_last_partial_chunk(self):
        for threshold in ("auto", "-32"):
            with self.subTest(threshold=threshold):
                result = self.invoke("silence-detector", self.silent, "--threshold", threshold,
                                     "--padding", "0", "--end", "1.25")
                self.assertEqual(result.returncode, 0, result.stderr)
                info = json.loads(result.stdout)
                self.assertAlmostEqual(info["totalDuration"], 2)
                self.assertAlmostEqual(info["analysisRange"]["end"], 1.25, places=4)
                self.assertEqual(len(info["silentRanges"]), 1)
                self.assertAlmostEqual(info["silentRanges"][0]["end"], 1.25, places=4)

    def test_silent_first_track_cannot_hide_a_second_track(self):
        path = self.folder / "two-tracks.mov"
        subprocess.run(["xcrun", "swift", "-module-cache-path", self.folder / "modules",
                        ROOT / "Tests/fixtures/two_audio_tracks.swift", self.silent, self.music, path],
                       check=True, timeout=120)
        result = self.invoke("silence-detector", path, "--threshold", "-35", "--padding", "0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("one audio track", result.stderr)
        self.assertFalse(result.stdout)

    def test_stereo_dialogue_is_not_cancelled_by_downmix(self):
        path = self.folder / "opposite-polarity.wav"
        frames = array("h")
        for sample in range(44100 * 2):
            value = int(16000 * math.sin(sample * 0.2))
            frames.extend([value, -value])
        with wave.open(str(path), "wb") as stream:
            stream.setnchannels(2)
            stream.setsampwidth(2)
            stream.setframerate(44100)
            stream.writeframes(frames.tobytes())
        result = self.invoke("silence-detector", path, "--threshold", "-35",
                             "--start", "0.25", "--end", "1.75", "--padding", "0")
        self.assertEqual(result.returncode, 0, result.stderr)
        info = json.loads(result.stdout)
        self.assertEqual(info["audioTrackCount"], 1)
        self.assertEqual(info["silentRanges"], [])
        self.assertAlmostEqual(info["analysisRange"]["start"], 0.25)

    def test_short_voiced_interval_is_not_wholly_silent(self):
        result = self.invoke("silence-detector", self.music, "--start", "0", "--end", "0.65", "--padding", "0")
        self.assertEqual(result.returncode, 0, result.stderr)
        for span in json.loads(result.stdout)["silentRanges"]:
            self.assertGreater(span["start"], 0)

    def test_invalid_ranges_or_options_do_not_fall_back_to_whole_file(self):
        for args in (["--start", "1", "--end", "0.5"], ["--padding", "-1"],
                     ["--threshold", "typo"], ["--end", "nan"], ["--start"]):
            with self.subTest(args=args):
                result = self.invoke("silence-detector", self.silent, *args)
                self.assertNotEqual(result.returncode, 0)
                self.assertTrue(result.stderr)
                self.assertFalse(result.stdout)

    def test_analyzers_reject_invalid_bpm_and_sensitivity(self):
        for name in ("beat-detector", "structure-analyzer"):
            for args in (["0.5", "60", "-1"], ["0.5", "200", "60"], ["nan"], ["typo"]):
                with self.subTest(name=name, args=args):
                    result = self.invoke(name, self.silent, *args)
                    self.assertEqual(result.returncode, 1)
                    self.assertIn("BPM", json.loads(result.stdout)["error"])

    def test_analyzers_agree_on_generated_beat_grid(self):
        grids = []
        for name in ("beat-detector", "structure-analyzer"):
            result = self.invoke(name, self.music)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
            info = json.loads(result.stdout)
            self.assertAlmostEqual(info["bpm"], 120, delta=1)
            self.assertGreaterEqual(len(info["beats"]), 15)
            self.assertLess(info["beats"][-1], 8)
            grids.append(info["beats"])
        # Structure analysis publishes the same grid rounded to milliseconds.
        self.assertEqual(len(grids[0]), len(grids[1]))
        for exact, rounded in zip(*grids):
            self.assertAlmostEqual(exact, rounded, delta=0.0005)
