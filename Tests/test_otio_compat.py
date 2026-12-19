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


PROJECT = '<fcpxml><event><project name="京都"><sequence><spine/></sequence></project></event></fcpxml>'
READY = {"capabilities": {"fcpxmlImportAcknowledgement": True, "fcpxmlProjectReceiptVerified": True,
                          "otioTimelineConversionV3": True, "otioTimelineConversionV2": True}}
IMPORTED = {"importOK": True, "importKind": "project", "status": "imported", "verifiedProjectCount": 1}
ACCEPTED = {"importOK": True, "importKind": "project", "status": "accepted"}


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
            xml = PROJECT

            def call(method, **params):
                if method == "system.version":
                    return READY
                if method == "fcpxml.export":
                    Path(params["path"]).parent.mkdir(exist_ok=True)
                    Path(params["path"]).write_text(xml, encoding="utf-8")
                    return {"status": "ok", "bytes": len(xml.encode()), "path": params["path"]}
                else:
                    self.assertEqual(method, "fcpxml.import")
                    self.assertEqual(params, {"xml": xml, "internal": True, "requireProject": True})
                return IMPORTED

            with patch.object(self.module.bridge, "call", call):
                result = json.loads(self.module.export_otio(str(path)))
                self.assertEqual(result["bytes"], len(xml.encode()))
                self.assertEqual(json.loads(self.module.import_otio(str(path)))["status"], "imported")

    def test_native_import_is_never_retried_as_an_adapter_import(self):
        responses = [READY, {"status": "ok", "fcpxml": PROJECT}, READY, {"error": "connection lost"}]
        with patch.object(self.module.bridge, "call", side_effect=responses) as bridge, \
                patch.object(self.module.otio_adapter, "convert") as adapter:
            report = self.module.import_otio(otio_json="{}")
            self.assertIsInstance(report, self.module.FailedResult)
            self.assertIn("connection lost", report)
            self.assertEqual([c.args[0] for c in bridge.call_args_list],
                             ["system.version", "otio.toFCPXML", "system.version", "fcpxml.import"])
            adapter.assert_not_called()

    def test_import_probes_and_requires_an_exact_receipt_without_replay(self):
        for flag in (None, False, 1, "true"):
            probe = {"capabilities": {} if flag is None else {"fcpxmlImportAcknowledgement": flag}}
            with patch.object(self.module.bridge, "call", return_value=probe) as call:
                self.assertIn("Update", self.module.import_fcpxml(PROJECT))
                call.assert_called_once_with("system.version")
        for reply in (dict(IMPORTED, importKind="clips"), dict(IMPORTED, importOK=1),
                      dict(IMPORTED, status="ok"), {"error": "Rejected"}):
            with patch.object(self.module.bridge, "call", side_effect=[READY, reply]) as call:
                self.assertTrue(self.module.import_fcpxml(PROJECT).startswith("Error:"))
                self.assertEqual(call.call_count, 2)
        with patch.object(self.module.bridge, "call", return_value=IMPORTED) as call:
            self.assertIn("Unconfirmed", self.module.import_fcpxml(PROJECT, internal=False))
            call.assert_called_once()
        clips = "<fcpxml><event><asset-clip/></event></fcpxml>"
        with patch.object(self.module.bridge, "call", return_value=dict(ACCEPTED, importKind="clips")) as call:
            self.assertEqual(json.loads(self.module.import_fcpxml(clips))["status"], "accepted")
            self.assertIs(call.call_args.kwargs["requireProject"], False)
            call.assert_called_once()

    def test_project_receipts_fail_closed_and_never_replay_after_cancellation(self):
        docs = [{"xml": PROJECT}, {"xml": PROJECT}, {"xml": PROJECT}]
        for bad in (dict(ACCEPTED, accepted=False), dict(ACCEPTED, status="cancelled"),
                    dict(ACCEPTED, status="failed"), dict(ACCEPTED, cancelled=True),
                    dict(ACCEPTED, success=False), dict(ACCEPTED, status="imported"),
                    dict(IMPORTED, verifiedProjectCount=True), dict(IMPORTED, verifiedProjectCount=2),
                    dict(IMPORTED, uncertain=True), {"error": "lost reply"}):
            with self.subTest(bad=bad), patch.object(self.module.otio_adapter, "convert", return_value=docs), \
                    patch.object(self.module.bridge, "call", side_effect=[READY, IMPORTED, READY, bad]) as call:
                result = self.module.import_otio(path="collection.aaf")
                self.assertIsInstance(result, self.module.FailedResult)
                report = json.loads(result)
                self.assertEqual((report["status"], report["timelines_imported"], report["timelines_accepted"]),
                                 ("partial", 1, 0))
                self.assertEqual(report["skippedIndices"], [2])
                self.assertEqual(call.call_count, 4)
        two = PROJECT.replace("</event>", '<project name="京都"><sequence><spine/></sequence></project></event>')
        for n in (1, 2, 3):
            with patch.object(self.module.bridge, "call", side_effect=[READY, dict(IMPORTED, verifiedProjectCount=n)]) as call:
                report = self.module.import_fcpxml(two)
                self.assertEqual(report.startswith("Error:"), n != 2)
                self.assertEqual(call.call_count, 2)
        with patch.object(self.module.bridge, "call", side_effect=[
                {"capabilities": {"fcpxmlImportAcknowledgement": True}}, ACCEPTED]) as call:
            self.assertIn("Update", self.module.import_fcpxml(PROJECT))
            self.assertEqual(json.loads(self.module.import_fcpxml(PROJECT, internal=False)), ACCEPTED)
            self.assertEqual(call.call_count, 2)

    def test_adapter_only_host_accepts_without_claiming_completion(self):
        timeline = '<asset-clip duration="300/30s"><audio lane="-1" ref="music" duration="240/24s"/></asset-clip>'
        xml = PROJECT.replace("<spine/>", "<spine>" + timeline + "</spine>")
        probe = {"capabilities": {"fcpxmlImportAcknowledgement": True, "fcpxmlProjectReceiptVerified": True,
                                  "otioTimelineConversionV2": True, "otioTimelineConversionV3": 1}}
        docs = [{"summary": {"name": "Mixed"}, "xml": xml}]
        with patch.object(self.module.otio_adapter, "convert", return_value=docs), \
                patch.object(self.module.bridge, "call", side_effect=[probe, probe, ACCEPTED]) as call:
            report = json.loads(self.module.import_otio(path="京都.otio"))
        self.assertEqual(report["status"], "accepted")
        self.assertEqual((report["timelines_imported"], report["timelines_accepted"]), (0, 1))
        self.assertEqual([c.args[0] for c in call.call_args_list], ["system.version", "system.version", "fcpxml.import"])
        self.assertIn(timeline, call.call_args.kwargs["xml"])
        self.assertIs(call.call_args.kwargs["requireProject"], True)
        with patch.object(self.module.otio_adapter, "convert", return_value=[{"xml": "<fcpxml><clip/></fcpxml>"}]), \
                patch.object(self.module.bridge, "call") as call:
            self.assertIsInstance(self.module.import_otio(path="clips.edl"), self.module.FailedResult)
            call.assert_not_called()

    def test_adapter_output_reprobes_import_capability_after_pure_conversion(self):
        docs = [{"xml": PROJECT}]
        for flag in (None, False, 1, "true"):
            legacy = {"capabilities": {} if flag is None else {"fcpxmlImportAcknowledgement": flag}}
            with self.subTest(flag=flag), patch.object(self.module.otio_adapter, "convert", return_value=docs), \
                    patch.object(self.module.bridge, "call", side_effect=[{}, legacy]) as call:
                result = self.module.import_otio(otio_json="{}")
                self.assertIsInstance(result, self.module.FailedResult)
                self.assertIn("Update", result)
                self.assertEqual([c.args[0] for c in call.call_args_list], ["system.version", "system.version"])

    def test_partial_collection_import_identifies_the_failed_project(self):
        docs = [{"summary": {"name": "One"}, "xml": PROJECT},
                {"summary": {"name": "Two"}, "error": "conversion failed"},
                {"summary": {"name": "Three"}, "xml": PROJECT}]
        with patch.object(self.module.otio_adapter, "convert", return_value=docs), \
                patch.object(self.module.bridge, "call", side_effect=[READY, IMPORTED]) as bridge:
            result = json.loads(self.module.import_otio(path="collection.aaf"))
            self.assertEqual(result["status"], "partial")
            self.assertEqual(result["timelines_imported"], 1)
            self.assertEqual(result["details"][1]["name"], "Two")
            self.assertEqual(result["skippedIndices"], [2])
            self.assertEqual(bridge.call_count, 2)

    def test_failed_export_preserves_destination_and_cleans_intermediates(self):
        with self.fake_otio() as otio, tempfile.TemporaryDirectory() as folder:
            destination = Path(folder) / "New cut 🎥.otio"
            destination.write_text("original")
            sources = []

            def export(method, **params):
                if method == "system.version":
                    return READY
                source = Path(params["path"])
                sources.append(source)
                source.write_text(PROJECT)
                return {"status": "ok", "bytes": len(PROJECT.encode()), "path": str(source)}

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

    def test_legacy_xml_writer_cannot_truncate_or_reuse_an_existing_project(self):
        with tempfile.TemporaryDirectory() as folder:
            target = Path(folder) / "Été 東京.fcpxml"
            target.write_text("saved edit")
            for outcome in ("lost", "truncated", "wrong path", "zero bytes", "ok"):
                def export(method, **params):
                    if method == "system.version":
                        return {"capabilities": {"otioTimelineConversionV2": 1}}
                    staged = Path(params["path"])
                    self.assertNotEqual(staged, target)
                    self.assertFalse(staged.exists())
                    self.assertEqual(target.read_text(), "saved edit")
                    staged.write_text("<fcpxml>" if outcome == "truncated" else PROJECT)
                    if outcome == "lost":
                        return {"error": "lost reply"}
                    return {"status": "ok", "path": str(target if outcome == "wrong path" else staged),
                            "bytes": 0 if outcome == "zero bytes" else staged.stat().st_size}
                with self.subTest(outcome=outcome), patch.object(self.module.bridge, "call", side_effect=export) as call:
                    result = self.module.export_xml(str(target))
                    self.assertEqual(call.call_count, 2)
                    self.assertEqual(target.read_text(), PROJECT if outcome == "ok" else "saved edit")
                    files = list(Path(folder).iterdir())
                    self.assertEqual(len(files), 1)
                    self.assertTrue(files[0].samefile(target))
                    if outcome != "ok":
                        self.assertIn("Error:", result)
                    else:
                        self.assertEqual(json.loads(result)["path"], str(target))

    def test_v2_uses_unique_paths_and_respects_no_replace(self):
        with tempfile.TemporaryDirectory() as folder, patch("tempfile.gettempdir", return_value=folder):
            def export(method, **params):
                if method == "system.version":
                    return READY
                self.assertIs(params["replaceExisting"], False)
                target = Path(params["path"])
                self.assertFalse(target.exists())
                target.write_text(PROJECT)
                return {"status": "ok", "path": str(target), "bytes": target.stat().st_size}
            with patch.object(self.module.bridge, "call", side_effect=export) as call:
                paths = [json.loads(self.module.export_xml())["path"] for _ in range(2)]
                self.assertNotEqual(*paths)
                self.assertIn("Error:", self.module.export_xml(paths[0], replace_existing=False))
                self.assertEqual(call.call_count, 4)

    def test_flexmusic_replacement_is_opt_in_and_failure_preserves_original(self):
        with tempfile.TemporaryDirectory() as folder:
            target = Path(folder) / "My 音.wav"
            target.write_bytes(b"good audio")
            link = target.with_suffix(".link")
            link.symlink_to(target)
            render = self.module.flexmusic_render_to_file
            with patch.object(self.module.bridge, "call") as call:
                for path, replace in ((target, False), (target, 1), (link, True), (folder, True)):
                    self.assertIn("Error:", render("song", 2, str(path), "wav", replace))
                call.assert_not_called()
            for flag in (None, False, "true", 1):
                caps = {"otioTimelineConversionV2": True}
                if flag is not None:
                    caps["flexMusicSafePublication"] = flag
                with self.subTest(flag=flag), patch.object(self.module.bridge, "call", return_value={"capabilities": caps}) as call:
                    self.assertIn("Update", render("song", 2, str(target), "wav", True))
                    call.assert_called_once_with("system.version")
                    self.assertEqual(target.read_bytes(), b"good audio")

            def write(method, **params):
                if method == "system.version":
                    return {"capabilities": {"flexMusicSafePublication": True}}
                self.assertEqual(method, "flexmusic.renderToFile")
                self.assertIs(params["replaceExisting"], True)
                self.assertEqual(params["outputPath"], str(target))
                if outcome == "rejected":
                    return {"error": "Cannot render over source media"}
                if outcome == "lost":
                    return {"error": "lost reply"}
                target.write_bytes(b"new audio")
                return {"status": "ok", "path": str(target), "format": "wav",
                        "durationSeconds": 2, "fileSizeBytes": target.stat().st_size}
            for outcome in ("rejected", "lost", "ok"):
                with patch.object(self.module.bridge, "call", side_effect=write) as call:
                    result = render("song", 2, str(target), "wav", True)
                    self.assertEqual([c.args[0] for c in call.call_args_list], ["system.version", "flexmusic.renderToFile"])
                    self.assertEqual(target.read_bytes(), b"new audio" if outcome == "ok" else b"good audio")
                    if outcome == "ok":
                        self.assertEqual(json.loads(result)["path"], str(target))
                    else:
                        self.assertIn("Error:", result)

    def test_legacy_flexmusic_stages_new_files_exclusively(self):
        with tempfile.TemporaryDirectory() as folder:
            target = Path(folder) / "New 版本.wav"
            for outcome in ("lost", "empty", "bad format", "raced", "ok"):
                def write(method, **params):
                    if method == "system.version":
                        return {"capabilities": {"otioTimelineConversionV2": True}}
                    self.assertEqual(method, "flexmusic.renderToFile")
                    self.assertIs(params["replaceExisting"], False)
                    output = Path(params["outputPath"])
                    self.assertNotEqual(output, target)
                    output.write_bytes(b"" if outcome == "empty" else b"new audio")
                    if outcome == "lost":
                        return {"error": "lost reply"}
                    if outcome == "raced":
                        target.write_bytes(b"other writer")
                    return {"status": "ok", "path": str(output), "format": "m4a" if outcome == "bad format" else "wav",
                            "durationSeconds": 2, "fileSizeBytes": output.stat().st_size}
                with self.subTest(outcome=outcome), patch.object(self.module.bridge, "call", side_effect=write) as call:
                    result = self.module.flexmusic_render_to_file("song", 2, str(target), "wav", True)
                    self.assertEqual(call.call_count, 2)
                    if outcome == "ok":
                        self.assertEqual(target.read_bytes(), b"new audio")
                        self.assertEqual(json.loads(result)["path"], str(target))
                    else:
                        self.assertIn("Error:", result)
                        if outcome == "raced":
                            self.assertEqual(target.read_bytes(), b"other writer")
                            target.unlink()
                        self.assertFalse(target.exists())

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
