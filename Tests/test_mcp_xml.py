"""Behaviour shared by the Python and Swift FCPXML generators."""
import json
import unittest
import xml.etree.ElementTree as ET

if __package__:
    from .mcp_support import load_server_module
else:
    from mcp_support import load_server_module


class TimelineXMLTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()

    def generate(self, items):
        result = self.module.generate_fcpxml(event_name="E & F", project_name='Edit "版本" <1>',
                                             width=1280, height=720, frame_rate="29.97", items=json.dumps(items))
        return ET.fromstring(result)

    def test_titles_and_markers_use_escaped_text_and_defined_effects(self):
        root = self.generate([{"type": "gap", "duration": 1},
                              {"type": "transition", "duration": 0.4},
                              {"type": "title", "text": '🎥 < 和 > & "show"', "duration": 1},
                              {"type": "marker", "time": 1, "kind": "chapter", "name": "X & Y"}])
        self.assertEqual(root.find(".//event").get("name"), "E & F")
        self.assertEqual(root.find(".//project").get("name"), 'Edit "版本" <1>')
        self.assertEqual(root.find("./resources/format").get("width"), "1280")
        title = root.find(".//title")
        self.assertEqual(title.findtext("./text/text-style"), '🎥 < 和 > & "show"')
        self.assertEqual(title.find("chapter-marker").get("value"), "X & Y")
        self.assertEqual(title.find("chapter-marker").get("start"), "108000000/30000s")
        effects = {effect.get("id") for effect in root.findall("./resources/effect")}
        self.assertIn(title.get("ref"), effects)
        self.assertIn(root.find(".//transition/filter-video").get("ref"), effects)
        self.assertEqual(root.find(".//transition").get("offset"), "24024/30000s")
        self.assertEqual(root.find(".//sequence").get("duration"), "60060/30000s")

    def test_gap_rounding_and_marker_position_at_fractional_rate(self):
        root = self.generate([{"type": "gap", "duration": 0.15}, {"type": "gap", "duration": 0.15},
                              {"type": "marker", "time": 0.2, "kind": "todo"}])
        first, second = root.findall(".//gap")
        self.assertEqual(second.get("offset"), first.get("duration"))
        self.assertEqual(second.get("duration"), "5005/30000s")
        self.assertEqual(root.find(".//sequence").get("duration"), "9009/30000s")
        marker = second.find("./marker")
        self.assertEqual(marker.get("start"), "108002002/30000s")
        self.assertEqual(marker.get("duration"), "1001/30000s")
        self.assertEqual(marker.get("completed"), "0")

    def test_invalid_items_never_synthesize_a_different_timeline(self):
        for raw in ("{", "{}", '[{"type":"unknown"}]', '[{"duration":-1}]',
                    '[{"type":"transition"}]', '[{"type":"marker","time":20}]'):
            with self.subTest(raw=raw), self.assertRaises(ValueError):
                self.module.generate_fcpxml(items=raw)
