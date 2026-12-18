#!/usr/bin/env python3
import json
import sys
import tempfile
import types
import unittest
import xml.etree.ElementTree as ET
from contextlib import contextmanager
from pathlib import Path
from unittest.mock import Mock, patch

if __package__:
    from .mcp_support import load_server_module
else:
    from mcp_support import load_server_module


class FakeTrack(list):
    pass


class FakeTimeline:
    def __init__(self, tracks=None, name=""):
        self.tracks = tracks or []
        self.name = name


class FakeSerializableCollection(list):
    def __init__(self, children=None, name=""):
        super().__init__(children or [])
        self.name = name

    def find_children(self, descended_from_type):
        for child in self:
            if isinstance(child, descended_from_type):
                yield child
            if hasattr(child, "find_children"):
                yield from child.find_children(descended_from_type)


class FakeGap:
    def __init__(self, source_range=None):
        self.source_range = source_range


class FakeGeneratorReference:
    def __init__(self, generator_kind="", parameters=None):
        self.generator_kind = generator_kind
        self.parameters = parameters or {}


class FakeClip:
    def __init__(self, media_reference=None, source_range=None):
        self.media_reference = media_reference
        self.source_range = source_range


class OTIOCompatTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_server_module()

    @contextmanager
    def fake_otio(self, *, available_adapters=None, write_to_string=None):
        available_adapters = list(available_adapters or [])

        class FakeAdapters:
            def available_adapter_names(self_inner):
                return list(available_adapters)

            def write_to_string(self_inner, timeline, adapter_name, **kwargs):
                if write_to_string is None:
                    raise RuntimeError("write_to_string not configured")
                return write_to_string(timeline, adapter_name, **kwargs)

        fake_otio = types.SimpleNamespace(
            adapters=FakeAdapters(),
            schema=types.SimpleNamespace(
                Timeline=FakeTimeline,
                SerializableCollection=FakeSerializableCollection,
                Track=FakeTrack,
                Gap=FakeGap,
                Clip=FakeClip,
                GeneratorReference=FakeGeneratorReference,
            ),
        )

        previous = sys.modules.get("opentimelineio")
        sys.modules["opentimelineio"] = fake_otio
        try:
            yield fake_otio
        finally:
            if previous is None:
                sys.modules.pop("opentimelineio", None)
            else:
                sys.modules["opentimelineio"] = previous

    def test_adapter_candidates_prefer_modern_fcpxml_name(self):
        with self.fake_otio(available_adapters=["fcpx_xml", "fcpxml"]):
            self.assertEqual(
                self.module.otio_adapter._otio_fcpx_adapter_candidates(),
                ["fcpxml", "fcpx_xml"],
            )

    def test_clean_only_removes_direct_browser_assets(self):
        for indent in ("", "\n  ", "\n" + " " * 24):
            with self.subTest(indent=indent):
                xml = """<fcpxml><library location="file:///tmp/示例"><event>
                    <asset-clip ref="browser"><marker value="A"/></asset-clip>
                    <project><sequence><spine>
                    <asset-clip ref="story"/>
                    <gap><asset-clip ref="connected" lane="1"/></gap>
                    </spine></sequence></project>
                </event></library></fcpxml>"""
                xml = indent.join(line.strip() for line in xml.splitlines())
                root = ET.fromstring(self.module.otio_adapter._otio_fcpxml_clean_for_paste(xml))
                self.assertIsNone(root.find("library"))
                self.assertEqual([clip.get("ref") for clip in root.findall("./event//asset-clip")],
                                 ["story", "connected"])

    def test_exact_fractional_rates_survive_edl_conversion(self):
        normalize = self.module.otio_adapter._otio_normalize_rate
        for numerator in (24000, 30000, 48000, 60000):
            self.assertEqual(normalize(numerator / 1001), numerator / 1001)
        self.assertEqual(normalize(29.97), 30000 / 1001)
        self.assertEqual(normalize(30), 30)
        self.assertEqual(normalize(24.25), 24.25)

    def test_native_exchange_does_not_require_optional_modules(self):
        with tempfile.TemporaryDirectory() as folder, patch.dict(sys.modules, {"opentimelineio": None}):
            path = Path(folder) / "Été 京都.fcpxmld"
            xml = "<fcpxml><event/></fcpxml>"

            def call(method, **params):
                if method == "fcpxml.export":
                    Path(params["path"]).write_text(xml, encoding="utf-8")
                else:
                    self.assertEqual(method, "fcpxml.import")
                    self.assertEqual(params, {"xml": xml, "internal": True})
                return {"status": "ok"}

            with patch.object(self.module.bridge, "call", call):
                result = json.loads(self.module.export_otio(str(path)))
                self.assertEqual(result["bytes"], len(xml))
                self.assertEqual(json.loads(self.module.import_otio(str(path)))["status"], "ok")

    def test_native_import_is_never_retried_as_an_adapter_import(self):
        responses = [{"fcpxml": "<fcpxml/>"}, OSError("connection lost")]
        with patch.object(self.module.bridge, "call", side_effect=responses) as bridge, \
                patch.object(self.module.otio_adapter, "convert") as adapter:
            with self.assertRaisesRegex(OSError, "connection lost"):
                self.module.import_otio(otio_json="{}")
            self.assertEqual(bridge.call_count, 2)
            adapter.assert_not_called()

    def test_partial_collection_import_identifies_the_failed_project(self):
        docs = [{"summary": {"name": "One"}, "xml": "<fcpxml/>"},
                {"summary": {"name": "Two"}, "error": "conversion failed"}]
        with patch.object(self.module.otio_adapter, "convert", return_value=docs), \
                patch.object(self.module.bridge, "call", return_value={"status": "ok"}) as bridge:
            result = json.loads(self.module.import_otio(path="collection.aaf"))
            self.assertEqual(result["status"], "partial")
            self.assertEqual(result["timelines_imported"], 1)
            self.assertEqual(result["details"][1]["name"], "Two")
            bridge.assert_called_once()

    def test_failed_export_preserves_destination_and_cleans_intermediates(self):
        with self.fake_otio() as otio, tempfile.TemporaryDirectory() as folder:
            destination = Path(folder) / "New cut 🎥.otio"
            destination.write_text("original")
            sources = []

            def export(method, **params):
                source = Path(params["path"])
                sources.append(source)
                source.write_text("<fcpxml/>")
                return {"status": "ok"}

            def fail(timeline, path):
                Path(path).write_text("partial")
                raise ValueError("write failed")

            otio.adapters.write_to_file = Mock(side_effect=fail)
            with patch.object(self.module.bridge, "call", export), \
                    patch.object(self.module.otio_adapter, "_otio_read_fcpx_string", return_value=object()):
                for _ in range(2):
                    self.assertIn("write failed", self.module.export_otio(str(destination)))
            self.assertEqual(destination.read_text(), "original")
            self.assertEqual(len(set(sources)), 2)
            self.assertTrue(all(not source.exists() for source in sources))
            self.assertEqual(list(Path(folder).iterdir()), [destination])

    def test_adapter_operation_falls_back_to_legacy_name(self):
        with self.fake_otio(available_adapters=["fcpxml", "fcpx_xml"]):
            calls = []

            def operation(name):
                calls.append(name)
                if name == "fcpxml":
                    raise RuntimeError("missing plugin")
                return "ok"

            self.assertEqual(self.module.otio_adapter._otio_with_fcpx_adapter(operation), "ok")
            self.assertEqual(calls, ["fcpxml", "fcpx_xml"])

    def test_prepare_for_fcp_preserves_title_generators_across_metadata_variants(self):
        with self.fake_otio():
            title_kind = FakeClip(
                media_reference=FakeGeneratorReference(generator_kind="fcpx.title"),
                source_range="kind-range",
            )
            title_params = FakeClip(
                media_reference=FakeGeneratorReference(parameters={"text_xml": ["<text/>"]}),
                source_range="param-range",
            )
            non_title = FakeClip(
                media_reference=FakeGeneratorReference(generator_kind="fcpx.generator"),
                source_range="gap-range",
            )
            timeline = FakeTimeline(tracks=[FakeTrack([title_kind, title_params, non_title])])

            prepared = self.module.otio_adapter._otio_prepare_for_fcp(timeline)

            self.assertIs(prepared.tracks[0][0], title_kind)
            self.assertIs(prepared.tracks[0][1], title_params)
            self.assertIsInstance(prepared.tracks[0][2], FakeGap)
            self.assertEqual(prepared.tracks[0][2].source_range, "gap-range")

    def test_all_timelines_recurses_through_fcpxml_library_event_collections(self):
        with self.fake_otio():
            timeline_a = FakeTimeline(name="Project A")
            timeline_b = FakeTimeline(name="Project B")
            result = FakeSerializableCollection(
                [
                    FakeSerializableCollection([timeline_a], name="Event A"),
                    FakeSerializableCollection([timeline_b], name="Event B"),
                ],
                name="Library",
            )

            self.assertEqual(self.module.otio_adapter._otio_all_timelines(result), [timeline_a, timeline_b])
            self.assertIs(self.module.otio_adapter._otio_first_timeline(result), timeline_a)

    def test_read_fcpx_document_reads_package_entrypoint(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            package_path = Path(tmpdir) / "Example.fcpxmld"
            package_path.mkdir()
            info_path = package_path / "Info.fcpxml"
            info_path.write_text("<fcpxml version='1.14'/>", encoding="utf-8")

            self.assertEqual(
                self.module.otio_adapter._otio_read_fcpx_document(str(package_path)),
                "<fcpxml version='1.14'/>",
            )

    def test_read_fcpx_document_reports_missing_package_entrypoint(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            package_path = Path(tmpdir) / "Broken.fcpxmld"
            package_path.mkdir()

            with self.assertRaisesRegex(FileNotFoundError, "Info.fcpxml"):
                self.module.otio_adapter._otio_read_fcpx_document(str(package_path))

    def test_write_fcpx_string_passes_version_to_modern_adapter(self):
        calls = []

        def write_to_string(timeline, adapter_name, **kwargs):
            calls.append((adapter_name, kwargs))
            return "xml"

        with self.fake_otio(available_adapters=["fcpxml"], write_to_string=write_to_string):
            self.assertEqual(
                self.module.otio_adapter._otio_write_fcpx_string(FakeTimeline(), fcpxml_version="1.10"),
                "xml",
            )

        self.assertEqual(calls, [("fcpxml", {"fcpxml_version": "1.10"})])

    def test_write_fcpx_string_retries_without_version_for_legacy_adapter(self):
        calls = []

        def write_to_string(timeline, adapter_name, **kwargs):
            calls.append((adapter_name, kwargs))
            if "fcpxml_version" in kwargs:
                raise TypeError("unexpected keyword argument 'fcpxml_version'")
            return "legacy-xml"

        with self.fake_otio(available_adapters=["fcpx_xml"], write_to_string=write_to_string):
            self.assertEqual(
                self.module.otio_adapter._otio_write_fcpx_string(FakeTimeline(), fcpxml_version="1.10"),
                "legacy-xml",
            )

        self.assertEqual(
            calls,
            [
                ("fcpx_xml", {"fcpxml_version": "1.10"}),
                ("fcpx_xml", {}),
            ],
        )


if __name__ == "__main__":
    unittest.main()
