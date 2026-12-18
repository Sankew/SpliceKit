#!/usr/bin/env python3
import json
import os
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

if __package__:
    from .mcp_support import load_server_module
else:
    from mcp_support import load_server_module


try:
    import opentimelineio as otio
except ImportError:  # pragma: no cover - exercised via skip
    otio = None


@unittest.skipUnless(
    otio is not None and "fcpxml" in otio.adapters.available_adapter_names(),
    "These FCPXML 1.14 fixtures require the fcpxml adapter (see the fixture README)",
)
class OTIOUpstreamFixtureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()
        cls.fixture_root = Path(__file__).resolve().parent / "fixtures" / "upstream_otio_fcpxml"
        cls.transitions_fixture = cls.fixture_root / "fcpx_transitions.fcpxml"
        cls.package_fixture = cls.fixture_root / "Test Library.fcpxmld"

    def test_transition_fixture_preserves_dissolves(self):
        result = self.module.otio_adapter._otio_read_fcpx_string(
            self.transitions_fixture.read_text(encoding="utf-8")
        )
        timeline = self.module.otio_adapter._otio_first_timeline(result)
        summary = self.module.otio_adapter._otio_timeline_summary(timeline)

        transitions = [
            item
            for track in timeline.video_tracks()
            for item in track
            if isinstance(item, otio.schema.Transition)
        ]

        self.assertEqual(summary["name"], "Transitions_Test_Project")
        self.assertEqual(summary["tracks"], 1)
        self.assertEqual(summary["clips"], 3)
        # Each clip contributes 300 frames at 30 fps. The two dissolves overlap the clips.
        self.assertEqual(summary["duration_seconds"], 30.0)
        self.assertEqual(len(transitions), 2)
        track = timeline.video_tracks()[0]
        clips = [item for item in track if isinstance(item, otio.schema.Clip)]

        def start_frames(items):
            return [track.range_of_child(item).start_time.rescaled_to(30).value for item in items]

        self.assertEqual(start_frames(clips), [0, 300, 600])
        self.assertEqual(start_frames(transitions), [285, 585])
        for transition in transitions:
            self.assertEqual(transition.in_offset, otio.opentime.RationalTime(15, 30))
            self.assertEqual(transition.out_offset, otio.opentime.RationalTime(15, 30))

    def test_fcpxmld_package_fixture_reads_via_info_entrypoint(self):
        xml = self.module.otio_adapter._otio_read_fcpx_document(str(self.package_fixture))
        result = self.module.otio_adapter._otio_read_fcpx_string(xml)
        timelines = self.module.otio_adapter._otio_all_timelines(result)
        names = [self.module.otio_adapter._otio_timeline_summary(timeline)["name"] for timeline in timelines]

        self.assertIn("<fcpxml", xml)
        projects = ET.fromstring(xml).findall(".//project")
        self.assertEqual(names, [project.attrib["name"] for project in projects])

    def test_adapter_executable_handles_symlinks_unicode_and_both_protocols(self):
        executable = self.fixture_root.parents[2] / "MCP" / "otio-adapter"
        with tempfile.TemporaryDirectory(prefix="Été 東京 ") as folder:
            adapter = Path(folder) / "linked adapter"
            adapter.symlink_to(executable)
            path = Path(folder) / "編集 original.otio"
            env = {**os.environ, "SPLICEKIT_OTIO_PYTHON": sys.executable}
            request = {"operation": "export", "source": str(self.transitions_fixture), "path": str(path)}
            result = subprocess.run([adapter], input=json.dumps(request), env=env, capture_output=True,
                                    timeout=30, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout)["bytes"], path.stat().st_size)
            xml = Path(folder) / "編集 copy.fcpxml"
            result = subprocess.run([adapter, "import", path, xml], env=env, capture_output=True,
                                    timeout=30, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(len(ET.parse(xml).findall(".//transition")), 2)

    def test_title_parameters_in_real_otio_dictionary(self):
        ref = otio.schema.GeneratorReference(generator_kind="custom", parameters={"text_xml": ["<text/>"]})
        self.assertTrue(self.module.otio_adapter._otio_is_title_generator_reference(ref))


if __name__ == "__main__":
    unittest.main()
