#!/usr/bin/env python3
import errno
import hashlib
import json
import os
import wave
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


PROJECT = '<fcpxml><event><project name="京都"><sequence duration="0s"><spine/></sequence></project></event></fcpxml>'
READY = {"capabilities": {"fcpxmlImportAcknowledgement": True, "fcpxmlProjectReceiptVerified": True,
                          "fcpxmlImportDestinationVerified": True, "fcpxmlImportDestinationCapture": True,
                          "otioTimelineConversionV4": True,
                          "otioTimelineConversionV3": True, "otioTimelineConversionV2": True,
                          "fcpxmlVerifiedPublication": True, "fcpxmlStructureVerified": True, "fileRevisionVerified": True,
                          "fileExchangeVerified": True}}
XML_RECEIPT = {"status": "ok", "projectName": "京都", "durationSeconds": 0, "durationValue": 0, "durationTimescale": 24}
MUSIC_READY = {"capabilities": {"flexMusicSafePublication": True, "flexMusicVerifiedDuration": True,
                                "fileRevisionVerified": True, "fileExchangeVerified": True}}
IMPORTED = {"importOK": True, "importKind": "project", "status": "imported", "verifiedProjectCount": 1,
            "destinationToken": "Event-A"}
ACCEPTED = {"importOK": True, "importKind": "project", "status": "accepted", "destinationToken": "Event-A"}
CAPTURE = {"status": "ok", "destinationToken": "Event-A"}


def model_exchange(staged, target):
    # Model only the syscall result on volumes without RENAME_SWAP. Each
    # original inode remains available for the production post-swap checks.
    holding = staged.parent / ".held"
    staged.rename(holding)
    target.rename(staged)
    holding.rename(target)
    return 0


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
                Stack=FakeTrack,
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
                if method == "fcpxml.captureImportDestination":
                    self.assertEqual(params, {})
                    return CAPTURE
                if method == "fcpxml.export":
                    Path(params["path"]).parent.mkdir(exist_ok=True)
                    Path(params["path"]).write_text(xml, encoding="utf-8")
                    return {**XML_RECEIPT, "bytes": len(xml.encode()), "path": params["path"],
                            "fileIdentity": self.module._destination_stamp(Path(params["path"]))}
                else:
                    self.assertEqual(method, "fcpxml.import")
                    self.assertEqual(params, {"xml": xml, "internal": True, "requireProject": True,
                                              "expectedDestinationToken": "Event-A", "allowFileFallback": False})
                return IMPORTED

            with patch.object(self.module.bridge, "call", call):
                result = json.loads(self.module.export_otio(str(path)))
                self.assertEqual(result["bytes"], len(xml.encode()))
                self.assertEqual(json.loads(self.module.import_otio(str(path)))["status"], "imported")
            browser = "<fcpxml><event><asset-clip/></event></fcpxml>"
            (path / "Info.fcpxml").write_text(browser)
            with patch.object(self.module.bridge, "call",
                              side_effect=[READY, CAPTURE, READY, dict(ACCEPTED, importKind="clips")]) as calls:
                self.assertEqual(json.loads(self.module.import_otio(str(path)))["status"], "accepted")
                self.assertEqual(calls.call_args.kwargs, {"xml": browser, "internal": True, "requireProject": False,
                                                          "expectedDestinationToken": "Event-A", "allowFileFallback": False})

    def test_raw_bound_import_requires_a_project_unless_explicitly_disabled(self):
        browser = "<fcpxml><event><asset-clip/></event></fcpxml>"
        for xml in (PROJECT, browser):
            for options in ({}, {"requireProject": True}, {"requireProject": False},
                            {"requireProject": 0}, {"requireProject": 1}, {"requireProject": None},
                            {"requireProject": "false"}, {"requireProject": []}):
                params = {"xml": xml, "internal": True, "expectedDestinationToken": "Event-A", **options}
                required = options.get("requireProject", True)
                accepted = IMPORTED if xml == PROJECT else dict(ACCEPTED, importKind="clips")
                with self.subTest(params=params), patch.object(self.module.bridge, "call",
                                                              side_effect=[READY, accepted]) as call:
                    result = self.module.raw_call("fcpxml.import", json.dumps(params))
                    if type(required) is not bool or (xml == browser and required):
                        self.assertTrue(result.startswith("Error:"), result)
                        call.assert_not_called()
                    else:
                        self.assertEqual(json.loads(result), accepted)
                        self.assertEqual([c.args[0] for c in call.call_args_list], ["system.version", "fcpxml.import"])
                        self.assertEqual(call.call_args.kwargs, dict(params, requireProject=required, allowFileFallback=False))
                        self.assertIs(call.call_args.kwargs["requireProject"], required)
        with patch.object(self.module.bridge, "call") as call:
            for token in (None, "", 1):
                result = self.module.raw_call("fcpxml.import", json.dumps(
                    {"xml": browser, "internal": True, "expectedDestinationToken": token, "requireProject": False}))
                self.assertTrue(result.startswith("Error:"))
            duplicate = json.dumps(params)[:-1] + r', "require\u0050roject": false}'
            self.assertIn("Duplicate", self.module.raw_call("fcpxml.import", duplicate))
            call.assert_not_called()

    def test_native_import_is_never_retried_as_an_adapter_import(self):
        responses = [READY, CAPTURE, READY, {"status": "ok", "fcpxml": PROJECT}, READY, {"error": "connection lost"}]
        with patch.object(self.module.bridge, "call", side_effect=responses) as bridge, \
                patch.object(self.module.otio_adapter, "convert") as adapter:
            report = self.module.import_otio(otio_json="{}")
            self.assertIsInstance(report, self.module.FailedResult)
            self.assertIn("connection lost", report)
            self.assertEqual([c.args[0] for c in bridge.call_args_list],
                             ["system.version", "fcpxml.captureImportDestination", "system.version",
                              "otio.toFCPXML", "system.version", "fcpxml.import"])
            self.assertEqual(bridge.call_args.kwargs["expectedDestinationToken"], "Event-A")
            self.assertIs(bridge.call_args.kwargs["allowFileFallback"], False)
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
                    dict(IMPORTED, imported=False), dict(IMPORTED, parseOK=False), dict(ACCEPTED, parseOK=False),
                    dict(IMPORTED, destinationToken="event-a"), dict(ACCEPTED, destinationToken=""),
                    {"error": {"message": "Parse veto", "code": -1, "data": {"parseOK": False, "importOK": False}}},
                    dict(ACCEPTED, status="failed"), dict(ACCEPTED, cancelled=True),
                    dict(ACCEPTED, success=False), dict(ACCEPTED, status="imported"),
                    dict(IMPORTED, verifiedProjectCount=True), dict(IMPORTED, verifiedProjectCount=2),
                    dict(IMPORTED, uncertain=True), {"error": "lost reply"}):
            with self.subTest(bad=bad), patch.object(self.module.otio_adapter, "convert", return_value=docs), \
                    patch.object(self.module.bridge, "call", side_effect=[READY, CAPTURE, READY, IMPORTED, READY, bad]) as call:
                result = self.module.import_otio(path="collection.aaf")
                self.assertIsInstance(result, self.module.FailedResult)
                report = json.loads(result)
                self.assertEqual((report["status"], report["timelines_imported"], report["timelines_accepted"]),
                                 ("partial", 1, 0))
                self.assertEqual(report["skippedIndices"], [2])
                self.assertEqual(call.call_count, 6)
                self.assertEqual(call.call_args.kwargs["expectedDestinationToken"], "Event-A")
                self.assertEqual(report["details"][0]["destinationToken"], "Event-A")
                if isinstance(bad.get("error"), dict):
                    self.assertIn("parseOK", report["details"][1]["error"])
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

    def test_destination_switch_during_conversion_or_after_one_document_never_retargets(self):
        for switch in ("conversion", "after first", "after accepted", "stable"):
            destination = "Event-A"
            imported = []
            requests = []

            def adapter(request):
                nonlocal destination
                self.assertEqual(requests, ["system.version", "fcpxml.captureImportDestination"])
                if switch == "conversion":
                    destination = "Event-B"
                return [{"xml": PROJECT}, {"xml": PROJECT}]

            def call(method, **params):
                nonlocal destination
                requests.append(method)
                if method == "system.version":
                    return READY
                if method == "fcpxml.captureImportDestination":
                    self.assertEqual(params, {})
                    return dict(CAPTURE, destinationToken=destination)
                self.assertEqual(method, "fcpxml.import")
                self.assertIs(params["allowFileFallback"], False)
                self.assertIs(params["requireProject"], True)
                self.assertEqual(params["expectedDestinationToken"], "Event-A")
                if params["expectedDestinationToken"] != destination:
                    return {"error": {"message": "Event changed before submission", "data": {"importOK": False}}}
                imported.append(destination)
                if switch in ("after first", "after accepted"):
                    destination = "Event-B"
                return ACCEPTED if switch == "after accepted" else IMPORTED

            with self.subTest(switch=switch), patch.object(self.module.otio_adapter, "convert", side_effect=adapter) as convert, \
                    patch.object(self.module.bridge, "call", side_effect=call):
                result = self.module.import_otio(path="Cut.aaf")
                report = json.loads(result)
                count = {"conversion": 0, "after first": 1, "after accepted": 1, "stable": 2}[switch]
                accepted = int(switch == "after accepted")
                self.assertEqual(imported, ["Event-A"] * count)
                self.assertEqual(report["timelines_imported"], count - accepted)
                self.assertEqual(report["timelines_accepted"], accepted)
                if count:
                    self.assertEqual(report["details"][0]["destinationToken"], "Event-A")
                    self.assertEqual(report["details"][0]["status"], "accepted" if accepted else "imported")
                self.assertEqual(report["status"], ("error", "partial", "imported")[count])
                self.assertEqual(requests.count("fcpxml.captureImportDestination"), 1)
                self.assertEqual(requests.count("fcpxml.import"), min(count + 1, 2))
                convert.assert_called_once()
                if count < 2:
                    self.assertIsInstance(result, self.module.FailedResult)
                    self.assertEqual(report["failedIndex"], count)
                    self.assertEqual(report["skippedIndices"], [] if count else [1])
                    self.assertIn("Event changed", report["details"][count]["error"])

    def test_import_refuses_missing_capture_or_a_different_first_receipt(self):
        for flag in (None, False, "true", 1):
            caps = dict(READY["capabilities"])
            if flag is None:
                del caps["fcpxmlImportDestinationCapture"]
            else:
                caps["fcpxmlImportDestinationCapture"] = flag
            with self.subTest(flag=flag), patch.object(self.module.otio_adapter, "convert") as adapter, \
                    patch.object(self.module.bridge, "call", return_value={"capabilities": caps}) as call:
                self.assertIsInstance(self.module.import_otio("Cut.aaf"), self.module.FailedResult)
                call.assert_called_once_with("system.version")
                adapter.assert_not_called()
        for bad in ({}, {"status": "ok"}, dict(CAPTURE, destinationToken=" "), dict(CAPTURE, uncertain=True),
                    dict(CAPTURE, status="cancelled"), {"error": "no event"}):
            with self.subTest(bad=bad), patch.object(self.module.otio_adapter, "convert") as adapter, \
                    patch.object(self.module.bridge, "call", side_effect=[READY, bad]) as call:
                self.assertIsInstance(self.module.import_otio("Cut.otio"), self.module.FailedResult)
                self.assertEqual(call.call_count, 2)
                adapter.assert_not_called()
        for receipt in (dict(ACCEPTED, destinationToken="Event-B"), dict(IMPORTED, destinationToken="Event-B")):
            with patch.object(self.module.otio_adapter, "convert", return_value=[{"xml": PROJECT}]), \
                    patch.object(self.module.bridge, "call", side_effect=[READY, CAPTURE, READY, receipt]) as call:
                self.assertIsInstance(self.module.import_otio("Cut.edl"), self.module.FailedResult)
                self.assertEqual(call.call_count, 4)

    def test_collection_uses_first_destination_and_legacy_allows_only_a_single_handoff(self):
        docs = [{"xml": PROJECT}, {"xml": PROJECT}]
        with patch.object(self.module.otio_adapter, "convert", return_value=docs), \
                patch.object(self.module.bridge, "call", side_effect=[READY, CAPTURE, READY, ACCEPTED, READY, IMPORTED]) as call:
            report = json.loads(self.module.import_otio(path="collection.aaf"))
            self.assertEqual((report["timelines_accepted"], report["timelines_imported"]), (1, 1))
            first, second = [c.kwargs for c in call.call_args_list if c.args[0] == "fcpxml.import"]
            self.assertEqual(first["expectedDestinationToken"], "Event-A")
            self.assertEqual(second["expectedDestinationToken"], "Event-A")
            self.assertIs(first["allowFileFallback"], False)
            self.assertIs(second["allowFileFallback"], False)
        legacy = {"capabilities": {"fcpxmlImportAcknowledgement": True, "fcpxmlProjectReceiptVerified": True}}
        with patch.object(self.module.otio_adapter, "convert", return_value=docs), \
                patch.object(self.module.bridge, "call", side_effect=[legacy, legacy, IMPORTED]) as call:
            self.assertIn("Update", self.module.import_otio(path="collection.aaf"))
            result = json.loads(self.module.import_fcpxml(PROJECT))
            self.assertEqual(result["status"], "accepted")
            self.assertIs(result["imported"], False)
            self.assertNotIn("verifiedProjectCount", result)
            self.assertEqual([c.args[0] for c in call.call_args_list], ["system.version", "system.version", "fcpxml.import"])

    def test_adapter_refuses_container_marks_before_any_import(self):
        with self.fake_otio() as otio, patch.object(self.module.bridge, "call", side_effect=[READY, CAPTURE] * 3) as call:
            for index in range(3):
                track = FakeTrack()
                nested = FakeTrack([track])
                stack = FakeTrack([nested])
                (stack, nested, track)[index].markers = ["Keep this note"]
                otio.adapters.read_from_file = Mock(return_value=FakeTimeline(stack))
                self.assertIn("Track and Stack markers", self.module.import_otio(path="collection.aaf"))
            self.assertEqual([c.args[0] for c in call.call_args_list], ["system.version", "fcpxml.captureImportDestination"] * 3)

    def test_marked_generator_stops_adapter_before_any_gap_or_submission(self):
        plain = FakeClip(FakeGeneratorReference("color"), "first")
        marked = FakeClip(FakeGeneratorReference("color"), "second")
        marked.markers = ["Keep this note"]
        track = FakeTrack([plain, FakeTrack([FakeTrack([marked])])])
        timeline = FakeTimeline([track])
        writer = Mock(return_value=PROJECT)
        with self.fake_otio(write_to_string=writer) as otio, \
                patch.object(self.module.bridge, "call", side_effect=[READY, CAPTURE]) as call:
            otio.adapters.read_from_file = Mock(return_value=timeline)
            report = self.module.import_otio(path="Cut.aaf")
            self.assertIsInstance(report, self.module.FailedResult)
            self.assertIn("marker on a non-title generator", report)
            self.assertIs(track[0], plain)
            self.assertIs(track[1][0][0], marked)
            self.assertEqual(marked.markers, ["Keep this note"])
            writer.assert_not_called()
            self.assertEqual([c.args[0] for c in call.call_args_list], ["system.version", "fcpxml.captureImportDestination"])

    def test_native_refusal_never_falls_back_to_an_adapter_that_would_drop_a_generator_marker(self):
        generator = {"OTIO_SCHEMA": "GeneratorReference.1", "generator_kind": "color"}
        title = dict(generator, generator_kind="fcpx.title")
        for legacy, ref, marked, allowed in (
            (True, generator, True, False), (False, generator, True, False),
            (False, dict(generator, parameters={"text_xml": []}), True, False),
            (True, title, True, True), (False, dict(generator, parameters={"text_style_def_xml": ["style"]}), True, True),
            (False, generator, False, True),
        ):
            clip = {"markers": [{"name": "Keep"}] if marked else []}
            if legacy:
                clip.update(OTIO_SCHEMA="Clip.1", media_reference=ref)
            else:
                clip.update(OTIO_SCHEMA="Clip.2", active_media_reference_key="chosen",
                            media_references={"DEFAULT_MEDIA": title, "chosen": ref})
            raw = json.dumps({"children": [{"tracks": {"children": [{"children": [{"OTIO_SCHEMA": "Clip.2"}, clip]}]}}]})
            responses = [READY, CAPTURE, READY, {"error": "unsupported timeline"}] + ([READY, IMPORTED] if allowed else [])
            with self.subTest(clip=clip), tempfile.TemporaryDirectory() as folder, \
                    patch.object(self.module.otio_adapter, "convert", return_value=[{"xml": PROJECT}]) as convert, \
                    patch.object(self.module.bridge, "call", side_effect=responses) as call:
                path = Path(folder) / "京都.otio"
                path.write_text(raw, encoding="utf-8")
                report = self.module.import_otio(otio_json=raw) if legacy else self.module.import_otio(path=str(path))
                methods = [c.args[0] for c in call.call_args_list]
                self.assertEqual(methods.count("otio.toFCPXML"), 1)
                self.assertEqual(methods.count("fcpxml.import"), int(allowed))
                if allowed:
                    self.assertEqual(json.loads(report)["status"], "imported")
                    convert.assert_called_once_with({"operation": "import", "path": "", "otio_json": raw, "rate": 0})
                    self.assertEqual(call.call_args.kwargs["expectedDestinationToken"], "Event-A")
                else:
                    self.assertIsInstance(report, self.module.FailedResult)
                    self.assertIn("marker on a non-title generator", report)
                    convert.assert_not_called()

    def test_adapter_only_host_accepts_without_claiming_completion(self):
        timeline = '<asset-clip duration="300/30s"><audio lane="-1" ref="music" duration="240/24s"/></asset-clip>'
        xml = PROJECT.replace("<spine/>", "<spine>" + timeline + "</spine>")
        probe = {"capabilities": dict(READY["capabilities"], otioTimelineConversionV4=1)}
        docs = [{"summary": {"name": "Mixed"}, "xml": xml}]
        with patch.object(self.module.otio_adapter, "convert", return_value=docs), \
                patch.object(self.module.bridge, "call", side_effect=[probe, CAPTURE, probe, probe, ACCEPTED]) as call:
            report = json.loads(self.module.import_otio(otio_json="{}"))
        self.assertEqual(report["status"], "accepted")
        self.assertEqual((report["timelines_imported"], report["timelines_accepted"]), (0, 1))
        self.assertEqual([c.args[0] for c in call.call_args_list],
                         ["system.version", "fcpxml.captureImportDestination", "system.version", "system.version", "fcpxml.import"])
        self.assertIn(timeline, call.call_args.kwargs["xml"])
        self.assertIs(call.call_args.kwargs["requireProject"], True)
        with patch.object(self.module.otio_adapter, "convert", return_value=[{"xml": "<fcpxml><clip/></fcpxml>"}]), \
                patch.object(self.module.bridge, "call", side_effect=[READY, CAPTURE]) as call:
            self.assertIsInstance(self.module.import_otio(path="clips.edl"), self.module.FailedResult)
            self.assertEqual(call.call_count, 2)

    def test_adapter_output_reprobes_import_capability_after_pure_conversion(self):
        docs = [{"xml": PROJECT}]
        for flag in (None, False, 1, "true"):
            legacy = {"capabilities": {} if flag is None else {"fcpxmlImportAcknowledgement": flag}}
            with self.subTest(flag=flag), patch.object(self.module.otio_adapter, "convert", return_value=docs), \
                    patch.object(self.module.bridge, "call", side_effect=[READY, CAPTURE, {}, legacy]) as call:
                result = self.module.import_otio(otio_json="{}")
                self.assertIsInstance(result, self.module.FailedResult)
                self.assertIn("Update", result)
                self.assertEqual([c.args[0] for c in call.call_args_list],
                                 ["system.version", "fcpxml.captureImportDestination", "system.version", "system.version"])

    def test_partial_collection_import_identifies_the_failed_project(self):
        docs = [{"summary": {"name": "One"}, "xml": PROJECT},
                {"summary": {"name": "Two"}, "error": "conversion failed"},
                {"summary": {"name": "Three"}, "xml": PROJECT}]
        with patch.object(self.module.otio_adapter, "convert", return_value=docs), \
                patch.object(self.module.bridge, "call", side_effect=[READY, CAPTURE, READY, IMPORTED]) as bridge:
            result = json.loads(self.module.import_otio(path="collection.aaf"))
            self.assertEqual(result["status"], "partial")
            self.assertEqual(result["timelines_imported"], 1)
            self.assertEqual(result["details"][1]["name"], "Two")
            self.assertEqual(result["skippedIndices"], [2])
            self.assertEqual(bridge.call_count, 4)

    def test_adapter_requires_explicit_boolean_consent_before_converting(self):
        with self.fake_otio() as otio, tempfile.TemporaryDirectory() as folder:
            source = Path(folder) / "Source.fcpxml"
            source.write_text(PROJECT)
            otio.adapters.read_from_string = Mock(return_value=object())

            def write(timeline, path, **options):
                self.assertNotEqual(Path(path), target)
                Path(path).write_bytes(b"converted")

            otio.adapters.write_to_file = Mock(side_effect=write)
            for suffix in (".otio", ".edl", ".aaf", ".otioz"):
                target = Path(folder) / ("Cut" + suffix)
                request = {"operation": "export", "source": str(source), "path": str(target)}
                with self.subTest(suffix=suffix):
                    first = self.module.otio_adapter.convert(request)
                    self.assertEqual((first["path"], first["bytes"], target.read_bytes()), (str(target), 9, b"converted"))
                    target.write_bytes(b"edit")
                    original = target.lstat()
                    otio.adapters.read_from_string.reset_mock()
                    otio.adapters.write_to_file.reset_mock()
                    for fields in ({}, {"replaceExisting": False}, {"replaceExisting": "true"},
                                   {"replaceExisting": 1}, {"replaceExisting": None}):
                        with self.assertRaises((FileExistsError, ValueError)):
                            self.module.otio_adapter.convert({**request, **fields})
                        self.assertEqual(target.read_bytes(), b"edit")
                        self.assertTrue(os.path.samestat(original, target.lstat()))
                    otio.adapters.read_from_string.assert_not_called()
                    otio.adapters.write_to_file.assert_not_called()
                    if suffix == ".otioz":
                        with self.assertRaises(FileExistsError):
                            self.module.otio_adapter.convert(dict(request, replaceExisting=True))
                        self.assertEqual(target.read_bytes(), b"edit")
                    else:
                        with patch.object(self.module.otio_adapter, "_exchange_files", model_exchange):
                            report = self.module.otio_adapter.convert(dict(request, replaceExisting=True))
                        self.assertIs(report["fileExchangeVerified"], True)
                        self.assertEqual(Path(report["recoveryPath"]).read_bytes(), b"edit")
                        self.assertEqual(target.read_bytes(), b"converted")
                        otio.adapters.write_to_file.assert_called_once()

    def test_both_file_conversions_preserve_late_files_even_with_consent(self):
        adapter = self.module.otio_adapter
        link = os.link
        with self.fake_otio(write_to_string=lambda *a: PROJECT) as otio, tempfile.TemporaryDirectory() as folder:
            otio.adapters.read_from_string = Mock(return_value=object())
            otio.adapters.write_to_file = Mock(side_effect=lambda tl, path: Path(path).write_bytes(b"converted"))
            otio.adapters.read_from_file = Mock(return_value=FakeTimeline())
            xml, edit = Path(folder) / "Cut.fcpxml", Path(folder) / "Cut.otio"
            archive = Path(folder) / "Cut.otioz"
            for op, source, target in (("export", xml, archive), ("export", xml, edit), ("import", edit, xml)):
                source.write_text(PROJECT if op == "export" else "source edit")
                original = source.read_bytes()
                for replace in (False, True):
                    target.unlink(missing_ok=True)

                    def race(staged, destination, **options):
                        self.assertEqual(destination, target)
                        target.write_text("late edit")
                        identities.append(target.lstat())
                        return link(staged, destination, **options)

                    identities = []
                    with self.subTest(op=op, replace=replace), patch.object(os, "link", side_effect=race) as publish:
                        with self.assertRaises(FileExistsError):
                            adapter.convert_file(op, str(source), str(target), replace)
                        publish.assert_called_once()
                        self.assertEqual(target.read_text(), "late edit")
                        self.assertTrue(os.path.samestat(target.lstat(), identities[0]))
                        self.assertEqual(source.read_bytes(), original)
                with self.assertRaises(FileExistsError):
                    adapter.convert_file(op, str(source), str(target))
                if target == archive:
                    with self.assertRaises(FileExistsError):
                        adapter.convert_file(op, str(source), str(target), True)
                    target.unlink()
                    continue
                with patch.object(adapter, "_exchange_files", model_exchange):
                    receipt = adapter.convert_file(op, str(source), str(target), True)
                recovered = Path(receipt["recoveryPath"])
                self.assertEqual(recovered.read_text(), "late edit")
                self.assertTrue(os.path.samestat(recovered.lstat(), identities[0]))
                self.assertEqual(target.read_text(), "converted" if op == "export" else PROJECT)
                self.assertEqual(source.read_bytes(), original)
                recovered.unlink()
                recovered.parent.rmdir()
                self.assertEqual(set(Path(folder).iterdir()), {source, target})

    def test_positional_and_mcp_replacements_keep_the_entry_displaced_at_commit(self):
        adapter = self.module.otio_adapter
        with self.fake_otio(write_to_string=lambda *a: PROJECT) as otio, tempfile.TemporaryDirectory() as folder:
            otio.adapters.read_from_string = Mock(return_value=object())
            otio.adapters.write_to_file = Mock(side_effect=lambda tl, path: Path(path).write_bytes(b"converted"))
            otio.adapters.read_from_file = Mock(return_value=FakeTimeline())
            for route in ("export", "import", "mcp"):
                source = Path(folder) / ("Source.otio" if route == "import" else "Source.fcpxml")
                source.write_text("source edit" if route == "import" else PROJECT)
                target = Path(folder) / ("Edit.fcpxml" if route == "import" else "Edit.otio")
                for scenario in ("new inode", "in place", "later save", "unsupported", "open writer",
                                 "native race", "unconfirmed"):
                    target.write_bytes(b"old")
                    original = target.lstat()
                    displaced = []
                    sidecars = []
                    real_exchange = adapter._exchange_files
                    code = 0

                    def exchange(stage, output):
                        nonlocal code
                        self.assertEqual(output, target)
                        self.assertEqual(output.read_bytes(), b"old")
                        if scenario == "unsupported":
                            sidecars.append(stage.parent / "keep")
                            sidecars[0].write_bytes(b"other save")
                            return errno.ENOTSUP
                        if scenario in ("new inode", "native race"):
                            competitor = target.with_suffix(".incoming")
                            competitor.write_bytes(b"new")
                            competitor.replace(output)
                        elif scenario == "in place":
                            output.write_bytes(b"new")
                            os.utime(output, ns=(original.st_atime_ns, original.st_mtime_ns))
                        displaced.append(output.lstat())
                        if scenario == "native race":
                            code = real_exchange(stage, output)
                            return code
                        model_exchange(stage, output)
                        if scenario == "later save":
                            output.write_bytes(b"later")
                        return errno.EIO if scenario == "unconfirmed" else 0

                    with self.subTest(route=route, scenario=scenario), \
                            patch.object(adapter, "_exchange_files", side_effect=exchange) as swap, \
                            patch.object(self.module, "_native_output", side_effect=lambda p, _: p.write_text(PROJECT)), \
                            target.open("r+b") as writer:
                        if route == "mcp":
                            text = self.module.export_otio(str(target), replace_existing=True)
                            if scenario != "open writer":
                                self.assertIn("Error:", text)
                        else:
                            try:
                                text = json.dumps(adapter.convert_file(route, str(source), str(target), True))
                                self.assertEqual(scenario, "open writer")
                            except (OSError, ValueError) as exc:
                                self.assertNotEqual(scenario, "open writer")
                                text = str(exc)
                        swap.assert_called_once()
                        if code:
                            self.assertIn(code, (errno.ENOTSUP, errno.EOPNOTSUPP, errno.EINVAL, errno.ENOSYS))
                            self.assertIn("fresh filename", text)
                            self.assertTrue(os.path.samestat(target.lstat(), displaced[0]))
                            self.assertEqual(target.read_bytes(), b"new")
                            continue
                        if scenario == "unsupported":
                            self.assertIn("fresh filename", text)
                            self.assertTrue(os.path.samestat(target.lstat(), original))
                            self.assertEqual(target.read_bytes(), b"old")
                            self.assertEqual(sidecars[0].read_bytes(), b"other save")
                            continue
                        result = json.loads(text[text.index("{"):])
                        self.assertEqual(result["path"], str(target))
                        self.assertIs(result["fileExchangeVerified"], scenario == "open writer")
                        recovered = Path(result["recoveryPath"])
                        self.assertTrue(os.path.samestat(recovered.lstat(), displaced[0]))
                        self.assertEqual(list(recovered.parent.iterdir()), [recovered])
                        if scenario == "open writer":
                            self.assertEqual(result["status"], "ok")
                            writer.write(b"new")
                            writer.flush()
                        else:
                            self.assertEqual(result["status"], "error")
                            self.assertIs(result["uncertain"], True)
                        self.assertEqual(recovered.read_bytes(), b"old" if scenario in ("later save", "unconfirmed") else b"new")
                        expected = PROJECT.encode() if route == "import" else b"converted"
                        self.assertEqual(target.read_bytes(), b"later" if scenario == "later save" else expected)

    def test_fresh_files_use_exclusive_rename_when_links_are_unavailable(self):
        adapter = self.module.otio_adapter
        exclusive = adapter._rename_exclusive
        with tempfile.TemporaryDirectory() as folder:
            for suffix in (".otio", ".edl", ".aaf", ".fcpxml"):
                for code in (errno.ENOTSUP, errno.EPERM):
                    for scenario in ("save", "race", "neither", "link conflict"):
                        target = Path(folder) / ("Cut" + suffix)
                        winner = []

                        def link(stage, output, **kwargs):
                            if scenario == "link conflict":
                                output.write_bytes(b"winner")
                                winner.append(output.lstat())
                                raise FileExistsError(errno.EEXIST, "occupied")
                            raise OSError(code, "links unavailable")

                        def move(stage, output):
                            if scenario == "race":
                                output.write_bytes(b"winner")
                                winner.append(output.lstat())
                            if scenario == "neither":
                                raise OSError(errno.ENOTSUP, "rename unavailable")
                            exclusive(stage, output)
                            # A second writer can occupy the old path after the move.
                            stage.write_bytes(b"late")

                        with self.subTest(suffix=suffix, code=code, scenario=scenario), \
                                patch.object(os, "link", side_effect=link), \
                                patch.object(adapter, "_rename_exclusive", side_effect=move) as rename:
                            try:
                                with adapter.staged_output(target, True) as staged:
                                    staged.write_bytes(b"fresh")
                                self.assertEqual(scenario, "save")
                                self.assertEqual(target.read_bytes(), b"fresh")
                                self.assertEqual(staged.read_bytes(), b"late")
                            except FileExistsError:
                                self.assertIn(scenario, ("race", "link conflict"))
                                self.assertTrue(os.path.samestat(winner[0], target.lstat()))
                                self.assertEqual(target.read_bytes(), b"winner")
                            except OSError as exc:
                                self.assertEqual(scenario, "neither")
                                self.assertIn("another volume", str(exc))
                                self.assertFalse(target.exists())
                            self.assertEqual(rename.call_count, 0 if scenario == "link conflict" else 1)
                            target.unlink(missing_ok=True)

    def test_fresh_files_verify_the_bytes_and_inode_delivered_by_each_primitive(self):
        adapter = self.module.otio_adapter
        link, rename = os.link, adapter._rename_exclusive
        routes = {"export": ".otio", "import": ".fcpxml", "client": ".otio", "xml": ".fcpxml", "music": ".wav"}
        with self.fake_otio(write_to_string=lambda *a: PROJECT) as otio:
            otio.adapters.read_from_string = Mock(return_value=object())
            otio.adapters.write_to_file = Mock(side_effect=lambda timeline, path: Path(path).write_bytes(b"converted"))
            otio.adapters.read_from_file = Mock(return_value=FakeTimeline())
            for route, suffix in routes.items():
                for primitive in ("link", "rename"):
                    for change in ("truncate", "rewrite", "substitute", "ok"):
                        with self.subTest(route=route, primitive=primitive, change=change), tempfile.TemporaryDirectory() as folder:
                            root = Path(folder)
                            source = root / ("source.otio" if route == "import" else "source.fcpxml")
                            source.write_text(PROJECT)
                            target = root / ("Cut" + suffix)
                            attempts, delivered = [], []

                            def after_commit(stage, output):
                                before = output.lstat()
                                data = output.read_bytes()
                                self.assertTrue(data)
                                if change == "substitute":
                                    other = root / "other"
                                    other.write_bytes(data)
                                    other.replace(output)
                                elif change != "ok":
                                    data = b"" if change == "truncate" else b"x" * len(data)
                                    output.write_bytes(data)
                                    os.utime(output, ns=(before.st_atime_ns, before.st_mtime_ns))
                                    self.assertEqual(output.lstat().st_mtime_ns, before.st_mtime_ns)
                                self.assertEqual(os.path.samestat(before, output.lstat()), change != "substitute")
                                if primitive == "rename":
                                    stage.write_bytes(b"new occupant")
                                delivered.append((stage, data, output.lstat()))

                            def commit_link(stage, output, **kwargs):
                                if output != target:
                                    return link(stage, output, **kwargs)
                                attempts.append("link")
                                if primitive == "rename":
                                    raise OSError(errno.ENOTSUP, "link unavailable")
                                link(stage, output, **kwargs)
                                after_commit(stage, output)

                            def commit_rename(stage, output):
                                rename(stage, output)
                                if output == target:
                                    attempts.append("rename")
                                    after_commit(stage, output)

                            def legacy(method, **params):
                                if method == "system.version":
                                    return {"capabilities": {}}
                                if method == "timeline.getDetailedState":
                                    return {"sequenceName": "京都", "itemCount": 0}
                                if method == "flexmusic.renderToFile":
                                    output = Path(params["outputPath"])
                                    with wave.open(str(output), "wb") as stream:
                                        stream.setparams((1, 2, 8000, 0, "NONE", ""))
                                        stream.writeframes(b"\0\0" * 8000)
                                    return {"status": "ok", "path": str(output), "format": "wav",
                                            "fileSizeBytes": output.stat().st_size, "durationSeconds": 1}
                                output = Path(params["path"])
                                output.write_text(PROJECT)
                                return dict(XML_RECEIPT, path=str(output), bytes=output.stat().st_size)

                            with patch.object(os, "link", side_effect=commit_link), \
                                    patch.object(adapter, "_rename_exclusive", side_effect=commit_rename), \
                                    patch.object(self.module.bridge, "call", side_effect=legacy) as bridge:
                                if route in ("export", "import"):
                                    try:
                                        result = adapter.convert_file(route, str(source), str(target))
                                        self.assertEqual(change, "ok")
                                    except adapter.UnconfirmedPublication as exc:
                                        result = json.loads(str(exc))
                                else:
                                    if route == "client":
                                        text = self.module.export_otio(str(target))
                                    elif route == "music":
                                        text = self.module.flexmusic_render_to_file("song", 1, str(target), "wav")
                                    else:
                                        text = self.module.export_xml(str(target))
                                    self.assertEqual(text.startswith("Error:"), change != "ok")
                                    result = json.loads(text[text.index("{"):])
                                    self.assertEqual(bridge.call_count, 2 if route == "music" else 3)
                            self.assertEqual(attempts, ["link"] if primitive == "link" else ["link", "rename"])
                            (stage, data, identity), = delivered
                            self.assertTrue(os.path.samestat(identity, target.lstat()))
                            self.assertEqual(target.read_bytes(), data)
                            self.assertEqual(source.read_text(), PROJECT)
                            self.assertEqual(result["path"], str(target))
                            if change == "ok":
                                self.assertEqual(result["status"], "ok")
                                self.assertEqual(target.lstat().st_nlink, 1)
                                if primitive == "link":
                                    self.assertFalse(stage.exists())
                            else:
                                self.assertEqual(result["status"], "error")
                                self.assertIs(result["uncertain"], True)
                                self.assertEqual(result["stagingPath"], str(stage))
                                self.assertTrue(stage.exists())
                            if primitive == "rename":
                                self.assertEqual(stage.read_bytes(), b"new occupant")

    def test_outer_export_keeps_an_uncertain_inner_publication(self):
        adapter = self.module.otio_adapter
        link = os.link
        with self.fake_otio() as otio, tempfile.TemporaryDirectory() as folder:
            otio.adapters.read_from_string = Mock(return_value=object())
            otio.adapters.write_to_file = Mock(side_effect=lambda timeline, path: Path(path).write_bytes(b"converted"))
            target = Path(folder) / "Cut.otio"

            def commit(stage, output, **kwargs):
                link(stage, output, **kwargs)
                output.write_bytes(b"competing")

            with patch.object(os, "link", side_effect=commit) as publishes, \
                    patch.object(self.module, "_native_output", side_effect=lambda path, _: path.write_text(PROJECT)):
                result = self.module.export_otio(str(target))
            self.assertTrue(result.startswith("Error:"))
            details = json.loads(result[result.index("{"):])
            self.assertIs(details["uncertain"], True)
            self.assertEqual(Path(details["path"]).read_bytes(), b"competing")
            self.assertTrue(Path(details["path"]).samefile(details["stagingPath"]))
            self.assertFalse(target.exists())
            publishes.assert_called_once()

    def test_bundle_delivery_verifies_the_root_and_relative_contents_after_rename(self):
        adapter = self.module.otio_adapter
        rename = adapter._rename_exclusive
        timeline = b'{"target_url":"media/camera.mov"}'

        def write_bundle(_, path):
            stage = Path(path)
            (stage / "media").mkdir(parents=True)
            (stage / "content.otio").write_bytes(timeline)
            (stage / "media/camera.mov").write_bytes(b"original")

        with self.fake_otio() as otio:
            otio.adapters.read_from_string = Mock(return_value=object())
            otio.adapters.write_to_file = Mock(side_effect=write_bundle)
            for route in ("adapter", "client"):
                for change in ("substitute", "empty", "truncate", "rewrite", "refused", "ok"):
                    with self.subTest(route=route, change=change), tempfile.TemporaryDirectory() as folder:
                        root = Path(folder)
                        target, source = root / "Cut.otiod", root / "Source.fcpxml"
                        source.write_text(PROJECT)
                        commits = []

                        def commit(stage, output):
                            if output != target:
                                return rename(stage, output)
                            if change == "refused":
                                target.mkdir()
                                stage.rename(root / "displaced")
                            else:
                                rename(stage, target)
                                if change == "substitute":
                                    # Move the original children back. Only the root inode differs.
                                    target.rename(root / "displaced")
                                    target.mkdir()
                                    for item in list((root / "displaced").iterdir()):
                                        item.rename(target / item.name)
                                elif change == "empty":
                                    for item in list(target.iterdir()):
                                        item.rename(root / item.name)
                                elif change == "truncate":
                                    (target / "content.otio").write_bytes(b"")
                                elif change == "rewrite":
                                    media = target / "media/camera.mov"
                                    stamp = media.lstat()
                                    media.write_bytes(b"modified")
                                    os.utime(media, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
                            stage.mkdir()
                            (stage / "keep").write_bytes(b"new occupant")
                            commits.append((stage, output.lstat()))
                            if change == "refused":
                                raise FileExistsError(errno.EEXIST, "occupied")

                        with patch.object(adapter, "_rename_exclusive", side_effect=commit), \
                                patch.object(self.module, "_native_output", side_effect=lambda p, _: p.write_text(PROJECT)):
                            if route == "adapter":
                                try:
                                    result = adapter.convert_file("export", str(source), str(target))
                                except adapter.UnconfirmedPublication as exc:
                                    result = json.loads(str(exc))
                            else:
                                text = self.module.export_otio(str(target))
                                self.assertEqual(text.startswith("Error:"), change != "ok")
                                result = json.loads(text[text.index("{"):])
                        (stage, identity), = commits
                        self.assertTrue(os.path.samestat(target.lstat(), identity))
                        self.assertEqual((stage / "keep").read_bytes(), b"new occupant")
                        self.assertEqual(result["path"], str(target))
                        if change == "ok":
                            self.assertEqual(result["status"], "ok")
                            self.assertEqual(result["bytes"], len(timeline) + 8)
                        else:
                            self.assertEqual(result["status"], "error")
                            self.assertIs(result["uncertain"], True)
                            self.assertEqual(result["stagingPath"], str(stage))
                        if change in ("empty", "refused"):
                            self.assertEqual(list(target.iterdir()), [])
                        else:
                            self.assertEqual((target / "content.otio").read_bytes(), b"" if change == "truncate" else timeline)
                            self.assertEqual((target / "media/camera.mov").read_bytes(),
                                             b"modified" if change == "rewrite" else b"original")

    def test_adapter_does_not_replace_a_late_empty_bundle_directory(self):
        with tempfile.TemporaryDirectory() as folder:
            target = Path(folder) / "Cut.otiod"
            with self.assertRaises(OSError):
                with self.module.otio_adapter.staged_output(target, True) as stage:
                    stage.mkdir()
                    (stage / "content.otio").write_text("new timeline")
                    target.mkdir()
                    original = target.lstat()
            self.assertTrue(os.path.samestat(target.lstat(), original))
            self.assertEqual(list(target.iterdir()), [])
            self.assertEqual(list(Path(folder).iterdir()), [target])

    def test_adapter_refuses_sources_aliases_and_replaced_destinations(self):
        adapter = self.module.otio_adapter
        with self.fake_otio() as otio, tempfile.TemporaryDirectory() as folder:
            source = Path(folder) / "Cut.fcpxml"
            source.write_text(PROJECT)
            alias = Path(folder) / "Alias.otio"
            target = Path(folder) / "Cut.otio"
            otio.adapters.read_from_string = Mock(return_value=object())
            for operation in ("export", "import"):
                for kind in ("same", "symlink", "hardlink"):
                    if kind == "symlink":
                        alias.symlink_to(source)
                    if kind == "hardlink":
                        os.link(source, alias)
                    with self.subTest(operation=operation, kind=kind), self.assertRaises((FileExistsError, ValueError)):
                        adapter.convert_file(operation, str(source), str(source if kind == "same" else alias))
                    with self.subTest(operation=operation, kind=kind), self.assertRaises(ValueError):
                        adapter.convert_file(operation, str(source), str(source if kind == "same" else alias), True)
                    self.assertEqual(source.read_text(), PROJECT)
                    alias.unlink(missing_ok=True)
            target.write_bytes(b"old")

            def change(timeline, path):
                Path(path).write_bytes(b"converted")
                replacement = Path(folder) / "new"
                replacement.write_bytes(b"new")
                replacement.replace(target)

            otio.adapters.write_to_file = Mock(side_effect=change)
            with self.assertRaisesRegex(ValueError, "changed"):
                adapter.convert_file("export", str(source), str(target), True)
            self.assertEqual(target.read_bytes(), b"new")
            self.assertEqual(source.read_text(), PROJECT)

    def test_client_contains_legacy_converter_and_guards_before_bridge_capture(self):
        with tempfile.TemporaryDirectory() as folder:
            target = Path(folder) / "Cut.otio"
            target.write_text("edit")
            winner = [target.lstat()]

            def capture(source, replace):
                self.assertIs(replace, False)
                source.write_text(PROJECT)
                if outcome == "during capture":
                    target.write_text("late")
                    winner.append(target.lstat())

            def legacy(request):
                self.assertIs(request["replaceExisting"], False)
                self.assertEqual(Path(request["source"]).read_text(), PROJECT)
                stage = Path(request["path"])
                self.assertNotEqual(stage, target)
                self.assertFalse(stage.exists())
                stage.write_text("converted")
                if outcome == "during conversion":
                    target.write_text("late")
                    winner.append(target.lstat())
                return {"path": str(stage), "status": "ok", "bytes": 7 if outcome == "wrong bytes" else 9}

            with patch.object(self.module.otio_adapter, "_exchange_files", model_exchange), \
                    patch.object(self.module, "_native_output", side_effect=capture) as native, \
                    patch.object(self.module.otio_adapter, "convert", side_effect=legacy) as converter:
                for options in ({}, {"replace_existing": False}, {"replace_existing": 1}):
                    self.assertIn("Error:", self.module.export_otio(str(target), **options))
                    self.assertEqual(target.read_text(), "edit")
                    self.assertTrue(os.path.samestat(target.lstat(), winner[0]))
                native.assert_not_called()
                converter.assert_not_called()
                for outcome in ("wrong bytes", "replace", "new", "during capture", "during conversion"):
                    if outcome in ("new", "during capture", "during conversion"):
                        target.unlink()
                    with self.subTest(outcome=outcome):
                        result = self.module.export_otio(str(target), replace_existing=outcome != "new")
                        if outcome in ("replace", "new"):
                            self.assertEqual(json.loads(result)["path"], str(target))
                            self.assertEqual(target.read_text(), "converted")
                            if outcome == "replace":
                                recovered = Path(json.loads(result)["recoveryPath"])
                                self.assertEqual(recovered.read_text(), "edit")
                                recovered.unlink()
                                recovered.parent.rmdir()
                        else:
                            self.assertIn("Error:", result)
                            self.assertEqual(target.read_text(), "edit" if outcome == "wrong bytes" else "late")
                            self.assertTrue(os.path.samestat(target.lstat(), winner[-1]))
                        self.assertEqual(list(Path(folder).iterdir()), [target])
                self.assertEqual(converter.call_count, 5)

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
                return {**XML_RECEIPT, "bytes": len(PROJECT.encode()), "path": str(source),
                        "fileIdentity": self.module._destination_stamp(source)}

            def fail(timeline, path):
                Path(path).write_text("partial")
                raise ValueError("write failed")

            otio.adapters.write_to_file = Mock(side_effect=fail)
            with patch.object(self.module.bridge, "call", export), \
                    patch.object(self.module.otio_adapter, "_otio_read_fcpx_string", return_value=object()):
                for _ in range(2):
                    self.assertIn("write failed", self.module.export_otio(str(destination), replace_existing=True))
            self.assertEqual(destination.read_text(), "original")
            self.assertEqual(len(set(sources)), 2)
            self.assertTrue(all(not source.exists() for source in sources))
            self.assertEqual(list(Path(folder).iterdir()), [destination])

    def test_legacy_xml_and_package_publication_only_creates_new_verified_files(self):
        for package in (False, True):
            with tempfile.TemporaryDirectory() as folder:
                path = Path(folder) / ("Été 東京.fcpxmld" if package else "Été 東京.fcpxml")
                if package:
                    path.mkdir()
                    (path / "sidecar").write_text("keep")
                target = path / "Info.fcpxml" if package else path
                for outcome in ("lost", "truncated", "wrong path", "zero bytes", "wrong project", "dangling", "raced", "swap", "ok"):
                    def export(method, **params):
                        if method == "system.version":
                            return {"capabilities": {"otioTimelineConversionV2": True}}
                        if method == "timeline.getDetailedState":
                            return {"sequenceName": "Other" if outcome == "wrong project" else "京都", "itemCount": 0}
                        staged = Path(params["path"])
                        self.assertNotEqual(staged, target)
                        self.assertNotIn(".fcpxmld", {p.suffix for p in staged.parents})
                        self.assertIs(params["replaceExisting"], False)
                        self.assertFalse(staged.exists())
                        xml = PROJECT
                        if outcome == "truncated":
                            xml = "<fcpxml>"
                        if outcome == "dangling":
                            xml = PROJECT.replace("<event>", '<resources><asset id="a" format="missing"/></resources><event>')
                        staged.write_text(xml)
                        if outcome == "lost":
                            return {"error": "lost reply"}
                        if outcome == "raced":
                            target.write_text("newer export")
                        identity = self.module._destination_stamp(staged)
                        identity.pop("sha256")  # Previous protected bridge.
                        if outcome == "swap":
                            identity["inode"] += 1
                        return {"status": "ok", "path": str(target if outcome == "wrong path" else staged),
                                "bytes": 0 if outcome == "zero bytes" else staged.stat().st_size, "fileIdentity": identity}
                    with self.subTest(package=package, outcome=outcome), \
                            patch.object(os, "link", side_effect=OSError(errno.ENOTSUP, "no links")), \
                            patch.object(self.module.bridge, "call", side_effect=export) as call:
                        result = self.module.export_xml(str(path), replace_existing=True)
                        self.assertEqual(call.call_count, 3)
                        if outcome == "ok":
                            self.assertEqual(json.loads(result)["path"], str(target))
                            self.assertNotIn("fileIdentity", json.loads(result))
                            self.assertEqual(target.read_text(), PROJECT)
                        else:
                            self.assertIn("Error:", result)
                            if outcome == "raced":
                                self.assertEqual(target.read_text(), "newer export")
                                target.unlink()
                            self.assertFalse(target.exists())
                        if package:
                            self.assertEqual((path / "sidecar").read_text(), "keep")
                for flag in (None, False, 1, "true"):
                    caps = {} if flag is None else {"fcpxmlVerifiedPublication": flag}
                    with patch.object(self.module.bridge, "call", return_value={"capabilities": caps}) as call:
                        self.assertIn("Update", self.module.export_otio(str(path), replace_existing=True))
                        call.assert_called_once_with("system.version")
                        self.assertEqual(target.read_text(), PROJECT)

    def test_xml_destination_policy_and_project_resource_closure(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            movie = root / "interview.mov"
            movie.write_text("footage")
            package = root / "review.fcpxmld"
            package.mkdir()
            sidecar = package / "other.fcpxml"
            sidecar.write_text(PROJECT)
            alias = root / "alias.xml"
            os.link(movie, alias)
            invalid = root / "blank.fcpxml"
            invalid.touch()
            with patch.object(self.module.bridge, "call") as call:
                for target in (movie, alias, sidecar, invalid):
                    self.assertIn("Error:", self.module.export_xml(str(target), True))
                call.assert_not_called()
                self.assertEqual(movie.read_text(), "footage")
                self.assertEqual(sidecar.read_text(), PROJECT)
            output = root / "verified.fcpxml"
            valid = ('<fcpxml><resources><format id="f"/><asset id="a" format="f"/></resources>'
                     '<project name="Cut"><sequence duration="25/25s" format="f"><spine>'
                     '<asset-clip ref="a"/></spine></sequence></project></fcpxml>')
            receipt = dict(XML_RECEIPT, path=str(output), projectName="Cut", durationValue=1, durationTimescale=1, durationSeconds=1)
            for xml in (valid.replace('ref="a"', 'ref="missing"'), valid.replace('ref="a"', 'ref="f"'),
                        valid.replace('ref="a"', ''), valid.replace('id="a"', 'id="f"'),
                        valid.replace('format="f"', 'format="a"'), valid.replace("Cut", "Other"),
                        valid.replace("25/25s", "26/25s"), valid.replace("25/25s", "0s"), valid.replace("25/25s", "1/0s")):
                output.write_text(xml)
                with self.subTest(xml=xml), self.assertRaises(self.module.BridgeError):
                    self.module._validate_output(dict(receipt, bytes=output.stat().st_size,
                                                      fileIdentity=self.module._destination_stamp(output)), output, {})
            output.write_text(valid)
            self.module._validate_output(dict(receipt, bytes=output.stat().st_size,
                                              fileIdentity=self.module._destination_stamp(output)), output, {})

    def test_legacy_package_refuses_invalid_child_times_and_reachable_cycles(self):
        gap = '<gap duration="2s"/>'
        ref = '<ref-clip ref="m" duration="2s"/>'

        def project(spine, media="", second=""):
            def resource(name, child):
                return f'<media id="{name}"><sequence duration="2s"><spine>{child}</spine></sequence></media>' if child else ""
            return (f'<fcpxml><resources>{resource("m", media)}{resource("n", second)}</resources>'
                    f'<project name="Cut"><sequence duration="2s"><spine>{spine}</spine></sequence></project></fcpxml>')

        connected = '<gap duration="2s"><ref-clip ref="m" lane="1" offset="0s" duration="2s"/>' \
                    '<ref-clip ref="m" lane="2" offset="0s" duration="2s"/></gap>'
        invalid = [project(ref, ref), project(ref, ref.replace('"m"', '"n"'), ref),
                   project('<gap/>'), project('<transition/>'), project('<gap duration="1/0s"/>'),
                   project('<gap duration="-1s"/>'), project('<gap duration="2s" offset="1/2147483648s"/>'),
                   project('<gap duration="2s" frameDuration="0s"/>'), project('<timept time="2s"/>'),
                   project('<keyframe time="bogus" value="1dB"/>')]
        with tempfile.TemporaryDirectory() as folder:
            package = Path(folder) / "Edit.fcpxmld"
            package.mkdir()
            sidecar, target = package / "notes", package / "Info.fcpxml"
            sidecar.write_text("keep")
            for xml in invalid + [project(gap), project(connected, gap)]:
                def capture(method, **params):
                    if method == "system.version":
                        return {"capabilities": {"fcpxmlVerifiedPublication": True}}
                    if method == "timeline.getDetailedState":
                        return {"sequenceName": "Cut", "duration": {"seconds": 2}}
                    stage = Path(params["path"])
                    stage.write_text(xml)
                    return {"status": "ok", "path": str(stage), "bytes": stage.stat().st_size}
                with self.subTest(xml=xml), patch.object(self.module.bridge, "call", side_effect=capture):
                    result = self.module.export_xml(str(package))
                    if xml in invalid:
                        self.assertIn("Error:", result)
                        self.assertFalse(target.exists())
                    else:
                        self.assertEqual(json.loads(result)["path"], str(target))
                        self.assertEqual(target.read_text(), xml)
                        target.unlink()
                    self.assertEqual(sidecar.read_text(), "keep")

    def test_xml_destination_change_during_probe_never_becomes_permission_to_overwrite(self):
        for existing in (False, True):
            with tempfile.TemporaryDirectory() as folder:
                target = Path(folder) / "Cut.xml"
                if existing:
                    target.write_text(PROJECT)
                    # The in-place edit below keeps the same byte count. Give
                    # it a distinct mtime even on a whole-second filesystem.
                    os.utime(target, (1_600_000_000, 1_600_000_000))

                def change(method):
                    target.write_text(PROJECT.replace("京都", "東京"))
                    return READY
                with patch.object(self.module.bridge, "call", side_effect=change) as call:
                    self.assertIn("changed", self.module.export_xml(str(target), True))
                    call.assert_called_once_with("system.version")
                    self.assertIn("東京", target.read_text())

    def test_equal_stat_fields_do_not_authorize_a_second_save(self):
        with tempfile.TemporaryDirectory() as folder:
            xml, edit = Path(folder) / "Cut.fcpxml", Path(folder) / "Cut.otio"
            xml.write_text(PROJECT)
            edit.write_bytes(b"old")
            fixed = {p: p.lstat() for p in (xml, edit)}
            lstat = Path.lstat

            def change(method):
                xml.write_text(PROJECT.replace("京都", "東京"))
                return READY

            with patch.object(Path, "lstat", lambda p: fixed[p] if p in fixed else lstat(p)):
                with patch.object(self.module.bridge, "call", side_effect=change) as call:
                    self.assertIn("changed", self.module.export_xml(str(xml), True))
                    call.assert_called_once_with("system.version")
                with self.assertRaisesRegex(ValueError, "changed"):
                    with self.module.otio_adapter.staged_output(edit, True) as staged:
                        staged.write_bytes(b"converted")
                        edit.write_bytes(b"new")
            self.assertIn("東京", xml.read_text())
            self.assertEqual(edit.read_bytes(), b"new")

    def test_final_xml_and_music_receipts_must_identify_the_file_still_present(self):
        with tempfile.TemporaryDirectory() as folder:
            for audio in (False, True):
                target = Path(folder) / ("Edit.wav" if audio else "Edit.fcpxml")
                original = b"audio" if audio else PROJECT.encode()
                other = b"other" if audio else PROJECT.replace('"', "'").encode()
                target.write_bytes(original)
                stamp = self.module._destination_stamp(target)
                params = {"format": "wav", "durationSeconds": 2} if audio else {}
                fields = dict(params, fileSizeBytes=len(original), requestedDurationSeconds=2, fittedDurationSeconds=2,
                              actualDurationSeconds=2, durationToleranceSeconds=0.1) if audio else dict(XML_RECEIPT, bytes=len(original))
                receipt = dict(fields, status="ok", path=str(target), fileIdentity=stamp)
                self.assertEqual(self.module._validate_output(receipt, target, params), receipt)
                recovery = target.with_suffix(".saved")
                recovery.write_bytes(other)
                approved = self.module._destination_stamp(recovery)
                exchanged = dict(receipt, fileExchangeVerified=True, recoveryPath=str(recovery))
                self.assertEqual(self.module._validate_output(exchanged, target, params, approved=approved), exchanged)
                for bad in (receipt, dict(exchanged, fileExchangeVerified=1), dict(exchanged, fileExchangeVerified=False),
                            dict(exchanged, recoveryPath=""), dict(exchanged, recoveryPath=str(target))):
                    with self.assertRaises(self.module.BridgeError):
                        self.module._validate_output(bad, target, params, approved=approved)
                recovery.write_bytes(original)
                with self.assertRaises(self.module.BridgeError):
                    self.module._validate_output(exchanged, target, params, approved=approved)
                for bad in (None, dict(stamp, mtimeNS=stamp["mtimeNS"] + 1), dict(stamp, sha256="0" * 64)):
                    with self.subTest(audio=audio, bad=bad), self.assertRaises(self.module.BridgeError):
                        self.module._validate_output(dict(receipt, fileIdentity=bad), target, params)
                replacement = Path(folder) / "replacement"
                replacement.write_bytes(other)
                replacement.replace(target)
                with self.assertRaises(self.module.BridgeError):
                    self.module._validate_output(receipt, target, params)
                self.assertEqual(target.read_bytes(), other)

    def test_native_exchange_needs_capability_and_preserves_rpc_conflict_without_retry(self):
        with tempfile.TemporaryDirectory() as folder:
            for method, ready in (("fcpxml.export", READY), ("flexmusic.renderToFile", MUSIC_READY)):
                audio = method.startswith("flexmusic")
                target = Path(folder) / ("Cut.wav" if audio else "Cut.fcpxml")
                target.write_text("old" if audio else PROJECT)
                recovery = target.with_suffix(".saved")
                recovery.write_bytes(b"winner")
                module = load_server_module()

                def export():
                    if audio:
                        return module.flexmusic_render_to_file("song", 2, str(target), "wav", True)
                    return module.export_xml(str(target), True)

                for flag in (None, False, 1, "true"):
                    caps = dict(ready["capabilities"])
                    if flag is None:
                        del caps["fileExchangeVerified"]
                    else:
                        caps["fileExchangeVerified"] = flag
                    with patch.object(module.bridge, "call", return_value={"capabilities": caps}) as call:
                        self.assertIn("Update", export())
                        call.assert_called_once_with("system.version")
                message = f"Save conflict. Inspect {target} and {recovery}."
                data = {"status": "error", "uncertain": True, "fileExchangeVerified": False, "error": message,
                        "path": str(target), "recoveryPath": str(recovery)}
                error = {"code": -32000, "message": message, "data": data}
                sock = Mock()
                sock.recv.side_effect = [json.dumps({"jsonrpc": "2.0", "id": 1, "result": ready}).encode() + b"\n",
                                         json.dumps({"jsonrpc": "2.0", "id": 2, "error": error}).encode() + b"\n"]
                with patch("socket.create_connection", return_value=sock):
                    result = export()
                self.assertIn("Error:", result)
                self.assertEqual(json.loads(result[result.index("{"):])["error"], error)
                self.assertEqual([json.loads(c.args[0])["method"] for c in sock.sendall.call_args_list],
                                 ["system.version", method])
                self.assertEqual(recovery.read_bytes(), b"winner")

                # A nominal success has also lost its authority if the retained
                # version no longer matches what we approved.
                stale = dict(data, status="ok", uncertain=False, fileExchangeVerified=True)
                del stale["error"]
                with patch.object(module.bridge, "call", side_effect=[ready, stale]) as call:
                    failed = export()
                self.assertEqual([c.args[0] for c in call.call_args_list], ["system.version", method])
                details = json.loads(failed[failed.index("{"):])
                for key in ("path", "recoveryPath", "status", "uncertain", "fileExchangeVerified"):
                    self.assertEqual(details[key], data[key])
                self.assertEqual(recovery.read_bytes(), b"winner")
                self.assertEqual(target.read_text(), "old" if audio else PROJECT)

    def test_retained_native_stage_reaches_the_caller_without_cleanup_or_retry(self):
        for kind in ("xml", "music", "converted"):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory() as folder:
                module = load_server_module()
                audio = kind == "music"
                target = Path(folder) / ("Cut." + {"xml": "fcpxml", "music": "wav", "converted": "otio"}[kind])
                original = b"existing" if audio else PROJECT.encode()
                target.write_bytes(original)
                before = target.lstat()
                data = b"unverified render" if audio else b""
                sock = Mock()
                errors = []

                def receive(_):
                    request = json.loads(sock.sendall.call_args.args[0])
                    reply = {"jsonrpc": "2.0", "id": request["id"]}
                    if request["method"] == "system.version":
                        reply["result"] = MUSIC_READY if audio else READY
                    else:
                        destination = Path(request["params"]["outputPath" if audio else "path"])
                        stage = destination.parent / ".retained" / destination.name
                        stage.parent.mkdir()
                        stage.write_bytes(data)
                        message = f"Could not verify output. Inspect {stage}"
                        error = {"code": -32000, "message": message,
                                 "data": {"error": message, "stagingPath": str(stage)}}
                        reply["error"] = error
                        errors.append(error)
                    return json.dumps(reply).encode() + b"\n"

                sock.recv.side_effect = receive
                with patch("socket.create_connection", return_value=sock), \
                        patch.object(module.otio_adapter, "convert") as convert:
                    if audio:
                        result = module.flexmusic_render_to_file("song", 1, str(target), "wav", True)
                    elif kind == "converted":
                        result = module.export_otio(str(target), replace_existing=True)
                    else:
                        result = module.export_xml(str(target), True)
                convert.assert_not_called()
                self.assertTrue(result.startswith("Error:"), result)
                (error,) = errors
                self.assertEqual(json.loads(result[result.index("{"):])["error"], error)
                self.assertEqual(Path(error["data"]["stagingPath"]).read_bytes(), data)
                self.assertTrue(os.path.samestat(before, target.lstat()))
                self.assertEqual(target.read_bytes(), original)
                self.assertEqual([json.loads(c.args[0])["method"] for c in sock.sendall.call_args_list],
                                 ["system.version", "flexmusic.renderToFile" if audio else "fcpxml.export"])

    def test_verified_package_publication_sends_recorded_file_identity(self):
        module = load_server_module()
        sock = Mock()
        with tempfile.TemporaryDirectory() as folder:
            package = Path(folder) / "Cut.fcpxmld"
            package.mkdir()
            target = package / "Info.fcpxml"
            target.write_text(PROJECT)
            (package / "sidecar").write_text("keep")
            original = target.lstat()
            expected = {"device": original.st_dev, "inode": original.st_ino, "size": original.st_size,
                        "mtimeNS": original.st_mtime_ns, "ctimeNS": original.st_ctime_ns,
                        "sha256": hashlib.sha256(target.read_bytes()).hexdigest()}
            def recv(_size):
                request = json.loads(sock.sendall.call_args.args[0])
                if request["id"] == 1:
                    response = READY
                else:
                    replacement = package / ".replacement"
                    replacement.write_text(PROJECT)
                    recovery = Path(folder) / "recovered.fcpxml"
                    target.rename(recovery)
                    replacement.rename(target)
                    response = dict(XML_RECEIPT, path=str(target), bytes=target.stat().st_size,
                                    fileExchangeVerified=True, recoveryPath=str(recovery),
                                    fileIdentity=module._destination_stamp(target))
                return json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": response}).encode() + b"\n"
            sock.recv.side_effect = recv
            with patch("socket.create_connection", return_value=sock):
                result = module.export_xml(str(package), True)
            receipt = json.loads(result)
            self.assertEqual(receipt["path"], str(target))
            self.assertIs(receipt["fileExchangeVerified"], True)
            self.assertEqual(Path(receipt["recoveryPath"]).read_text(), PROJECT)
            self.assertEqual(sock.sendall.call_count, 2)
            request = json.loads(sock.sendall.call_args.args[0])
            self.assertEqual(request["method"], "fcpxml.export")
            self.assertEqual(request["params"], {"path": str(target), "replaceExisting": True, "expectedDestination": expected})
            self.assertTrue(all(type(v) is int for k, v in request["params"]["expectedDestination"].items()
                                if k != "sha256"))
            self.assertEqual((package / "sidecar").read_text(), "keep")

    def test_verified_project_publication_preserves_nanoseconds_through_json_rpc(self):
        module = load_server_module()
        sock = Mock()
        sock.recv.side_effect = [
            json.dumps({"jsonrpc": "2.0", "id": 1, "result": READY}).encode() + b"\n",
            b'{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Destination changed"}}\n',
        ]
        # Adjacent nanoseconds collapse to one double. Supply them at lstat so
        # both the production stamp builder and wire encoder see the low bits.
        mtime_ns, ctime_ns = 1_700_000_000_123_456_789, 1_700_000_000_123_456_790
        self.assertNotEqual(int(float(mtime_ns)), mtime_ns)
        self.assertNotEqual(int(float(ctime_ns)), ctime_ns)
        with tempfile.TemporaryDirectory() as folder:
            target = Path(folder) / "Cut.fcpxml"
            target.write_text(PROJECT)
            lstat = Path.lstat

            def stamped_lstat(path):
                info = lstat(path)
                if path != target:
                    return info
                return types.SimpleNamespace(st_mode=info.st_mode, st_nlink=info.st_nlink, st_dev=info.st_dev,
                                             st_ino=info.st_ino, st_size=info.st_size,
                                             st_mtime_ns=mtime_ns, st_ctime_ns=ctime_ns)

            with patch.object(Path, "lstat", stamped_lstat), patch("socket.create_connection", return_value=sock):
                result = module.export_xml(str(target), True)
            self.assertIn("Destination changed", result)
            requests = [json.loads(call.args[0]) for call in sock.sendall.call_args_list]
            self.assertEqual([r["method"] for r in requests], ["system.version", "fcpxml.export"])
            stamp = requests[1]["params"]["expectedDestination"]
            self.assertIs(type(stamp["mtimeNS"]), int)
            self.assertIs(type(stamp["ctimeNS"]), int)
            self.assertEqual((stamp["mtimeNS"], stamp["ctimeNS"]), (mtime_ns, ctime_ns))
            self.assertEqual(target.read_text(), PROJECT)

    def test_verified_publication_uses_unique_paths_and_respects_no_replace(self):
        with tempfile.TemporaryDirectory() as folder, patch("tempfile.gettempdir", return_value=folder):
            def export(method, **params):
                if method == "system.version":
                    return READY
                self.assertIs(params["replaceExisting"], False)
                target = Path(params["path"])
                self.assertFalse(target.exists())
                target.write_text(PROJECT)
                return {**XML_RECEIPT, "path": str(target), "bytes": target.stat().st_size,
                        "fileIdentity": self.module._destination_stamp(target)}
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
            for key in MUSIC_READY["capabilities"]:
                for flag in (None, False, "true", 1):
                    caps = dict(MUSIC_READY["capabilities"])
                    if flag is None:
                        del caps[key]
                    else:
                        caps[key] = flag
                    with self.subTest(key=key, flag=flag), patch.object(self.module.bridge, "call", return_value={"capabilities": caps}) as call:
                        self.assertIn("Update", render("song", 2, str(target), "wav", True))
                        call.assert_called_once_with("system.version")
                        self.assertEqual(target.read_bytes(), b"good audio")

            def write(method, **params):
                if method == "system.version":
                    return MUSIC_READY
                self.assertEqual(method, "flexmusic.renderToFile")
                self.assertIs(params["replaceExisting"], True)
                self.assertEqual(params["outputPath"], str(target))
                self.assertEqual(params["expectedDestination"], self.module._destination_stamp(target))
                if outcome == "rejected":
                    return {"error": "Cannot render over source media"}
                if outcome == "lost":
                    return {"error": "lost reply"}
                recovery = Path(folder) / "recovered.wav"
                target.rename(recovery)
                target.write_bytes(b"new audio")
                return {"status": "ok", "path": str(target), "format": "wav", "fileIdentity": self.module._destination_stamp(target),
                        "fileExchangeVerified": True, "recoveryPath": str(recovery),
                        "durationSeconds": 2, "requestedDurationSeconds": 2, "fittedDurationSeconds": 2,
                        "actualDurationSeconds": 2.05, "durationToleranceSeconds": 0.1, "fileSizeBytes": target.stat().st_size}
            for outcome in ("rejected", "lost", "ok"):
                with patch.object(self.module.bridge, "call", side_effect=write) as call:
                    result = render("song", 2, str(target), "wav", True)
                    self.assertEqual([c.args[0] for c in call.call_args_list], ["system.version", "flexmusic.renderToFile"])
                    self.assertEqual(target.read_bytes(), b"new audio" if outcome == "ok" else b"good audio")
                    if outcome == "ok":
                        receipt = json.loads(result)
                        self.assertEqual(receipt["path"], str(target))
                        self.assertIs(receipt["fileExchangeVerified"], True)
                        self.assertEqual(Path(receipt["recoveryPath"]).read_bytes(), b"good audio")
                    else:
                        self.assertIn("Error:", result)

    def test_music_receipt_requires_requested_fitted_and_measured_lengths(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "song.wav"
            path.write_bytes(b"render")
            params = {"format": "wav", "durationSeconds": 10}
            reply = dict(params, status="ok", path=str(path), fileSizeBytes=6, requestedDurationSeconds=10,
                         fileIdentity=self.module._destination_stamp(path),
                         fittedDurationSeconds=10, actualDurationSeconds=10.05, durationToleranceSeconds=0.1)
            for change in ({"requestedDurationSeconds": 9}, {"fittedDurationSeconds": 1}, {"actualDurationSeconds": 1},
                           {"actualDurationSeconds": None}, {"actualDurationSeconds": True}, {"actualDurationSeconds": float("nan")},
                           {"fittedDurationSeconds": 9.92, "actualDurationSeconds": 10.08}, {"status": "cancelled"}):
                with self.subTest(change=change), self.assertRaises(self.module.BridgeError):
                    self.module._validate_output({**reply, **change}, path, params)
            self.assertEqual(self.module._validate_output(reply, path, params), reply)

    def test_legacy_flexmusic_stages_new_files_exclusively(self):
        with tempfile.TemporaryDirectory() as folder:
            target = Path(folder) / "New 版本.wav"
            for outcome in ("lost", "empty", "bad format", "short", "raced", "ok"):
                def write(method, **params):
                    if method == "system.version":
                        return {"capabilities": {"otioTimelineConversionV2": True}}
                    self.assertEqual(method, "flexmusic.renderToFile")
                    self.assertIs(params["replaceExisting"], False)
                    output = Path(params["outputPath"])
                    self.assertNotEqual(output, target)
                    if outcome == "empty":
                        output.touch()
                    else:
                        with wave.open(str(output), "wb") as stream:
                            stream.setparams((1, 2, 8000, 0, "NONE", ""))
                            stream.writeframes(b"\0\0" * (8000 if outcome == "short" else 16000))
                    if outcome == "lost":
                        return {"error": "lost reply"}
                    if outcome == "raced":
                        target.write_bytes(b"other writer")
                    return {"status": "ok", "path": str(output), "format": "m4a" if outcome == "bad format" else "wav",
                            "durationSeconds": 2, "fileSizeBytes": output.stat().st_size}
                with self.subTest(outcome=outcome), patch.object(os, "link", side_effect=OSError(errno.EPERM, "no links")), \
                        patch.object(self.module.bridge, "call", side_effect=write) as call:
                    result = self.module.flexmusic_render_to_file("song", 2, str(target), "wav", True)
                    self.assertEqual(call.call_count, 2)
                    if outcome == "ok":
                        self.assertEqual(json.loads(result)["actualDurationSeconds"], 2)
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
            title_kind.markers = ["Keep this title"]
            timeline = FakeTimeline(tracks=[FakeTrack([title_kind, title_params, non_title])])

            prepared = self.module.otio_adapter._otio_prepare_for_fcp(timeline)

            self.assertIs(prepared.tracks[0][0], title_kind)
            self.assertEqual(title_kind.markers, ["Keep this title"])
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
