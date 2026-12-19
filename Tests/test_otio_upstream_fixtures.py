#!/usr/bin/env python3
import errno
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from contextlib import contextmanager
from pathlib import Path
from unittest.mock import patch

if __package__:
    from .mcp_support import load_server_module
else:
    from mcp_support import load_server_module


try:
    import opentimelineio as otio
except ImportError:  # pragma: no cover - exercised via skip
    otio = None


REQUIRE_REAL_EXCHANGE = os.environ.get("SPLICEKIT_REQUIRE_REAL_EXCHANGE") == "1"
HAS_FCPXML = otio is not None and "fcpxml" in otio.adapters.available_adapter_names()


@unittest.skipUnless(
    HAS_FCPXML or REQUIRE_REAL_EXCHANGE,
    "These FCPXML 1.14 fixtures require the fcpxml adapter (see the fixture README)",
)
class OTIOUpstreamFixtureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not HAS_FCPXML:
            raise AssertionError("The physical exchange run requires OpenTimelineIO and its fcpxml adapter")
        cls.module = load_server_module()
        cls.fixture_root = Path(__file__).resolve().parent / "fixtures" / "upstream_otio_fcpxml"
        cls.transitions_fixture = cls.fixture_root / "fcpx_transitions.fcpxml"
        cls.package_fixture = cls.fixture_root / "Test Library.fcpxmld"

    def exchange_supported(self, folder):
        with tempfile.TemporaryDirectory(dir=folder) as scratch:
            left, right = Path(scratch) / "left", Path(scratch) / "right"
            left.write_bytes(b"a")
            right.write_bytes(b"b")
            code = self.module.otio_adapter._exchange_files(left, right)
            if REQUIRE_REAL_EXCHANGE:
                self.assertEqual(code, 0, "The focused exchange requires native RENAME_SWAP")
            self.assertIn(code, (0, errno.ENOTSUP, errno.EOPNOTSUPP, errno.ENOSYS, errno.EINVAL))
            self.assertEqual((left.read_bytes(), right.read_bytes()), (b"b", b"a") if not code else (b"a", b"b"))
            return code == 0

    def directory_record(self, path):
        info = path.lstat()
        self.assertTrue(stat.S_ISDIR(info.st_mode))
        self.assertEqual(path, path.resolve(strict=True))
        return {"path": str(path), "device": info.st_dev, "inode": info.st_ino}

    @contextmanager
    def exchange_fixture(self, client):
        if not REQUIRE_REAL_EXCHANGE:
            with tempfile.TemporaryDirectory() as folder:
                yield folder
            return
        self.assertEqual(sys.platform, "darwin")
        root = Path(tempfile.gettempdir()).resolve(strict=True)
        approved = {"path": os.environ["SPLICEKIT_EXCHANGE_ROOT"],
                    "device": int(os.environ["SPLICEKIT_EXCHANGE_DEVICE"]),
                    "inode": int(os.environ["SPLICEKIT_EXCHANGE_INODE"])}
        self.assertEqual(self.directory_record(root), approved)
        with tempfile.TemporaryDirectory(dir=root) as folder:
            child = Path(folder)
            directory = self.directory_record(child)
            self.assertEqual(child.parent, root)
            self.assertEqual(directory["device"], approved["device"])
            yield folder
            # Record direct syscall results in this process, independently of
            # the CLI receipts and the unsupported-volume discovery controls.
            for scenario in ("approved", "competitor"):
                self.assertEqual(self.directory_record(root), approved)
                self.assertEqual(self.directory_record(child), directory)
                observation = self.real_exchange(child, client, scenario)
                self.assertEqual(self.directory_record(root), approved)
                self.assertEqual(self.directory_record(child), directory)
                print("SPLICEKIT_EXCHANGE " + json.dumps(dict(observation, root=approved, directory=directory),
                                                          separators=(",", ":")), flush=True)

    def real_exchange(self, folder, client, scenario):
        adapter = self.module.otio_adapter
        native = adapter._exchange_files
        target = folder / f"{scenario}.otio"
        target.write_bytes(b"old")
        competing = scenario == "competitor"
        calls = []

        def record(path):
            stamp = adapter.file_identity(path)
            self.assertIsNotNone(stamp)
            self.assertEqual(stamp["device"], folder.lstat().st_dev)
            self.assertEqual(path, path.resolve(strict=True))
            return {"path": str(path), **{key: stamp[key] for key in ("device", "inode", "sha256")}}

        original = record(target)

        def observe(stage, output):
            self.assertEqual(output, target)
            self.assertEqual(stage.parent.parent, folder)
            self.assertEqual(record(target), original)
            candidate = record(stage)
            if competing:
                other = folder / "save"
                other.write_bytes(b"new")
                other.replace(target)
            displaced = record(target)
            self.assertEqual(displaced["inode"] != original["inode"], competing)
            code = native(stage, output)
            calls.append((code, candidate, displaced))
            return code

        with patch.object(adapter, "_exchange_files", new=observe):
            if client == "adapter":
                try:
                    receipt = adapter.convert_file("export", str(self.transitions_fixture), str(target), True)
                    self.assertFalse(competing)
                except ValueError as error:
                    self.assertTrue(competing)
                    receipt = json.loads(str(error))
            else:
                text = self.module.export_otio(str(target), replace_existing=True)
                self.assertEqual(text.startswith("Error:"), competing)
                receipt = json.loads(text[text.index("{"):])
        (code, candidate, displaced), = calls
        self.assertEqual(code, 0)
        self.assertEqual(receipt["path"], str(target))
        self.assertEqual(receipt["status"], "error" if competing else "ok")
        self.assertIs(receipt["fileExchangeVerified"], not competing)
        self.assertIs(receipt.get("uncertain", False), competing)
        recovery = Path(receipt["recoveryPath"])
        self.assertEqual(str(recovery), candidate["path"])
        output, retained = record(target), record(recovery)
        self.assertEqual(output, dict(candidate, path=str(target)))
        self.assertEqual(retained, dict(displaced, path=str(recovery)))
        self.assertEqual(recovery.read_bytes(), b"new" if competing else b"old")
        self.assertEqual(otio.adapters.read_from_file(str(target)).name, "Transitions_Test_Project")
        return {"client": client, "scenario": scenario, "nativeResult": code, "output": output,
                "recovery": retained, "displaced": displaced, "fileExchangeVerified": receipt["fileExchangeVerified"],
                "uncertain": receipt.get("uncertain", False)}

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

    def test_real_adapter_preserves_edits_and_requires_explicit_replacement_both_ways(self):
        executable = self.fixture_root.parents[2] / "MCP" / "otio-adapter"
        env = {**os.environ, "SPLICEKIT_OTIO_PYTHON": sys.executable}

        def invoke(*args, request=None, success=False):
            result = subprocess.run([executable, *args], env=env, capture_output=True, text=True,
                                    input=json.dumps(request) if request else None, timeout=30)
            self.assertEqual(result.returncode == 0, success, result.stderr or result.stdout)
            return result

        with self.exchange_fixture("adapter") as folder:
            xml, edit = Path(folder) / "Cut.fcpxml", Path(folder) / "Cut.otio"
            supported = self.exchange_supported(folder)

            def replace(*args, target, request=None):
                before = target.read_bytes()
                original = target.lstat()
                result = invoke(*args, request=request, success=supported)
                if supported:
                    receipt = json.loads(result.stdout)
                    self.assertIs(receipt["fileExchangeVerified"], True)
                    self.assertEqual(receipt["path"], str(target))
                    displaced = Path(receipt["recoveryPath"])
                    self.assertTrue(os.path.samestat(displaced.lstat(), original))
                    self.assertEqual(displaced.read_bytes(), before)
                    return receipt
                self.assertIn("fresh filename", result.stderr)
                self.assertTrue(os.path.samestat(target.lstat(), original))
                self.assertEqual(target.read_bytes(), before)
                # Continue testing conversion and both protocols on this volume.
                protocol = "json" if request else "positional"
                target.rename(target.with_name(target.name + "." + protocol + ".saved"))
                return None

            xml.write_bytes(self.transitions_fixture.read_bytes())
            edit.write_bytes(b"existing edit")
            request = {"operation": "export", "source": str(xml), "path": str(edit)}
            for fields in ({}, {"replaceExisting": False}):
                invoke(request={**request, **fields})
                self.assertEqual(edit.read_bytes(), b"existing edit")
            invoke("export", xml, edit)
            self.assertEqual(edit.read_bytes(), b"existing edit")
            receipt = replace(target=edit, request=dict(request, replaceExisting=True))
            if receipt is None:
                receipt = json.loads(invoke(request=request, success=True).stdout)
            self.assertEqual(receipt["bytes"], edit.stat().st_size)
            self.assertEqual(otio.adapters.read_from_file(str(edit)).name, "Transitions_Test_Project")
            edit.write_bytes(b"approved positional edit")
            if replace("export", xml, edit, "--replace-existing", target=edit) is None:
                invoke("export", xml, edit, success=True)
            self.assertEqual(otio.adapters.read_from_file(str(edit)).name, "Transitions_Test_Project")
            saved = edit.read_bytes()
            for operation, source in (("export", xml), ("import", edit)):
                before = source.read_bytes()
                invoke(operation, source, source)
                self.assertEqual(source.read_bytes(), before)
                invoke(operation, source, source, "--replace-existing")
                self.assertEqual(source.read_bytes(), before)
            xml.write_bytes(b"another edit")
            invoke("import", edit, xml)
            self.assertEqual(xml.read_bytes(), b"another edit")
            fresh = Path(folder) / "Fresh.fcpxml"
            invoke("import", edit, fresh, success=True)
            self.assertEqual(len(ET.parse(fresh).findall(".//transition")), 2)
            self.assertEqual(edit.read_bytes(), saved)
            env["SPLICEKIT_OTIO_MENU_XML"] = "1"
            captured = invoke("import", edit, xml, success=True)
            self.assertEqual(len(ET.fromstring(json.loads(captured.stdout)["fcpxml"]).findall(".//transition")), 2)
            self.assertEqual(xml.read_bytes(), b"another edit")
            del env["SPLICEKIT_OTIO_MENU_XML"]
            if replace("import", edit, xml, "--replace-existing", target=xml) is None:
                invoke("import", edit, xml, success=True)
            self.assertEqual(len(ET.parse(xml).findall(".//transition")), 2)
            self.assertEqual(edit.read_bytes(), saved)
            imported = invoke(request={"operation": "import", "path": str(edit)}, success=True)
            self.assertEqual(len(ET.fromstring(json.loads(imported.stdout)[0]["xml"]).findall(".//transition")), 2)
            self.assertEqual(edit.read_bytes(), saved)

    def test_real_adapter_export_through_python_client_protects_an_edit(self):
        def capture(source, replace):
            self.assertIs(replace, False)
            source.write_bytes(self.transitions_fixture.read_bytes())

        with patch.object(self.module, "_native_output", side_effect=capture), self.exchange_fixture("python") as folder:
            edit = Path(folder) / "Cut.otio"
            edit.write_bytes(b"existing edit")
            original = edit.lstat()
            for fields in ({}, {"replace_existing": False}):
                self.assertIn("Error:", self.module.export_otio(str(edit), **fields))
                self.assertEqual(edit.read_bytes(), b"existing edit")
            supported = self.exchange_supported(folder)
            result = self.module.export_otio(str(edit), replace_existing=True)
            if supported:
                report = json.loads(result)
                self.assertIs(report["fileExchangeVerified"], True)
                self.assertTrue(os.path.samestat(original, Path(report["recoveryPath"]).lstat()))
                self.assertEqual(Path(report["recoveryPath"]).read_bytes(), b"existing edit")
            else:
                self.assertIn("fresh filename", result)
                self.assertEqual(edit.read_bytes(), b"existing edit")
                edit = Path(folder) / "Fresh.otio"
                report = json.loads(self.module.export_otio(str(edit)))
            self.assertEqual((report["path"], report["bytes"]), (str(edit), edit.stat().st_size))
            self.assertEqual(otio.adapters.read_from_file(str(edit)).name, "Transitions_Test_Project")

    def test_real_adapter_refuses_marked_generators_in_json_positional_and_menu_imports(self):
        executable = self.fixture_root.parents[2] / "MCP" / "otio-adapter"
        env = {**os.environ, "SPLICEKIT_OTIO_PYTHON": sys.executable}
        env.pop("SPLICEKIT_OTIO_MENU_XML", None)
        span = otio.opentime.TimeRange(otio.opentime.RationalTime(0, 24), otio.opentime.RationalTime(24, 24))
        timeline = otio.schema.Timeline(name="Marked generator")
        track = otio.schema.Track(kind=otio.schema.TrackKind.Video)
        timeline.tracks.append(track)
        media = otio.schema.ExternalReference(target_url="file:///original.mov", available_range=span)
        track.append(otio.schema.Clip(name="Original", source_range=span, media_reference=media))
        generator = otio.schema.GeneratorReference(generator_kind="color", available_range=span)
        clip = otio.schema.Clip(name="Color", media_reference=generator, source_range=span)
        clip.markers.append(otio.schema.Marker(name="Keep", marked_range=span))
        track.append(clip)
        with tempfile.TemporaryDirectory() as folder:
            edit, xml = Path(folder) / "Cut.otio", Path(folder) / "Cut.fcpxml"
            otio.adapters.write_to_file(timeline, str(edit))
            original = edit.read_bytes()
            request = json.dumps({"operation": "import", "path": str(edit)})
            result = subprocess.run([executable], input=request, env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stderr)
            failed, = json.loads(result.stdout)
            self.assertIn("marker on a non-title generator", failed["error"])
            self.assertNotIn("xml", failed)
            for mode in ("fresh", "replace", "menu"):
                flags = []
                if mode == "replace":
                    xml.write_bytes(b"existing project")
                    flags.append("--replace-existing")
                if mode == "menu":
                    env["SPLICEKIT_OTIO_MENU_XML"] = "1"
                result = subprocess.run([executable, "import", edit, xml, *flags], env=env, capture_output=True,
                                        text=True, timeout=30)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("marker on a non-title generator", result.stderr)
                self.assertEqual(edit.read_bytes(), original)
                if mode == "fresh":
                    self.assertFalse(xml.exists())
                else:
                    self.assertEqual(xml.read_bytes(), b"existing project")

        generator.generator_kind = "Title"
        prepare = self.module.otio_adapter._otio_prepare_for_fcp
        self.assertEqual(prepare(timeline).tracks[0][1].markers[0].name, "Keep")
        generator.generator_kind = "color"
        clip.markers.clear()
        gap = prepare(timeline).tracks[0][1]
        self.assertIsInstance(gap, otio.schema.Gap)
        self.assertEqual(gap.source_range, span)

    def test_title_parameters_in_real_otio_dictionary(self):
        ref = otio.schema.GeneratorReference(generator_kind="custom", parameters={"text_xml": ["<text/>"]})
        self.assertTrue(self.module.otio_adapter._otio_is_title_generator_reference(ref))


if __name__ == "__main__":
    unittest.main()
