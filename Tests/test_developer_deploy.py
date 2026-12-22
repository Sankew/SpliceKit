"""Exercise the publisher on disposable trees, with fake host and signing commands."""
import argparse
from contextlib import contextmanager
import ctypes
import errno
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import patch

if __package__:
    from . import publisher_witness
    from .deploy_support import ROOT, deploy, fixture, universal
    from .mcp_support import load_server_module
else:
    import publisher_witness
    from deploy_support import ROOT, deploy, fixture, universal
    from mcp_support import load_server_module


RUN = subprocess.run


class DeveloperDeploymentTests(unittest.TestCase):
    def setUp(self):
        tmp = publisher_witness.fixture_directory(publisher_witness.DEPLOY, "SpliceKit publisher 東京 ")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.parent = self.home / "Applications/SpliceKit"
        self.app = self.parent / "Édition 版本.app"
        self.binary = fixture(self.app)
        self.saved = deploy.managed_identity(self.app)
        self.shared = self.parent / "tools"
        self.shared.mkdir()
        self.tool = self.shared / "beat-detector"
        self.tool.write_text("prior helper")
        self.scripts = self.home / deploy.SUPPORT / "lua"
        (self.scripts / "examples").mkdir(parents=True)
        (self.scripts / "lib").mkdir()
        (self.scripts / "examples/audio_ducking.lua").write_text("old custom script")
        (self.scripts / "lib/skutil.lua").write_text("old custom helper")
        self.root = self.home / "source"
        self.root.mkdir()
        for name in ("Scripts", "Lua Scripts"):
            (self.root / name).mkdir()
        for name in ("Makefile", "deploy.py"):
            shutil.copy2(ROOT / "Scripts" / name, self.root / "Scripts" / name)
        for relative in ("lib/skutil.lua", "examples/audio_ducking.lua", "lib/skducking_4_1.lua",
                         "examples/audio_ducking_4_1.lua"):
            dest = self.root / "Lua Scripts" / relative
            dest.parent.mkdir(exist_ok=True)
            shutil.copy2(ROOT / "Lua Scripts" / relative, dest)
        build = self.root / "build"
        build.mkdir()
        self.args = argparse.Namespace(
            app=str(self.app), expected=json.dumps(self.saved), launch=False,
            framework=build / "SpliceKit", license=build / "Lua-LICENSE.txt", info=build / "SpliceKit-Info.plist",
            mixer_resources=build / "RolesBasedMixer",
            vp9=build / "vp9/Codecs/SpliceKitVP9Decoder.bundle",
            mkv=build / "mkv/FormatReaders/SpliceKitMKVImport.bundle",
            tool=[build / "beat-detector"], entitlements=build / "entitlements.plist")
        self.args.framework.write_bytes(universal(6))
        (self.args.mixer_resources / "manual").mkdir(parents=True)
        (self.args.mixer_resources / "manual/index.html").write_text("mixer help")
        (self.args.mixer_resources / "manual/hardware.html").write_text("hardware guide")
        (self.args.mixer_resources / "LICENSE").write_text("mixer license")
        for file in [self.args.info, self.args.license, self.args.entitlements, *self.args.tool]:
            file.write_text("new payload")
            file.chmod(0o700)
        for plugin in (self.args.vp9, self.args.mkv):
            plugin.mkdir(parents=True)
            (plugin / "payload").write_text("replacement")
        self.bin = self.home / "bin"
        self.bin.mkdir()
        for name in deploy.MEDIA_HELPERS:
            tool = self.bin / name
            tool.write_text("fixture only")
            tool.chmod(0o700)
        self.pending = self.parent / deploy.PENDING
        self.processes = patch.object(deploy, "consumers", return_value={})
        self.consumers = self.processes.start()
        self.addCleanup(self.processes.stop)
        for stub in (patch.object(deploy, "copy_app", side_effect=shutil.copytree),
                     patch.dict(os.environ, PATH=str(self.bin)),
                     patch.object(Path, "home", return_value=self.home)):
            stub.start()
            self.addCleanup(stub.stop)
        # Source paths are relative to the checkout, just as in the make recipe.
        original = Path.cwd()
        os.chdir(self.root)
        self.addCleanup(os.chdir, original)

    def assert_preserved(self):
        self.assertEqual(deploy.managed_identity(self.app), self.saved)
        self.assertEqual((self.app / "prior").read_text(), "prior installation")
        self.assertEqual(self.tool.read_text(), "prior helper")
        self.assertFalse((self.shared / "yt-dlp").is_symlink())
        self.assertEqual((self.scripts / "examples/audio_ducking.lua").read_text(), "old custom script")
        self.assertFalse((self.scripts / "examples/audio_ducking_4_1.lua").exists())

    def test_stock_or_partially_linked_copy_cannot_be_selected(self):
        for linkage in ((False, False), (True, False)):
            self.binary.write_bytes(universal(linked=linkage))
            with self.assertRaises(RuntimeError):
                deploy.select(self.parent, requested=self.app)
        self.binary.write_bytes(universal())
        alias = self.parent / "Alias.app"
        alias.symlink_to(self.app)
        with self.assertRaises(RuntimeError):
            deploy.select(self.parent, requested=alias)
        outside = self.home / "Backup.app"
        fixture(outside)
        with self.assertRaises(RuntimeError):
            deploy.select(self.parent, requested=outside)

    def test_two_editions_require_an_unambiguous_selection(self):
        other = self.parent / "Final Cut Pro Creator Studio.app"
        fixture(other, "creator")
        with self.assertRaises(RuntimeError):
            deploy.select(self.parent)
        self.assertEqual(deploy.select(self.parent, edition="creator")[0], other)
        self.consumers.return_value = {307: other}
        with self.assertRaises(RuntimeError):
            deploy.select(self.parent, requested=self.app)
        self.assertEqual(deploy.select(self.parent, allow_running=True)[0], other)

    def test_standalone_helpers_block_deployment_without_identifying_an_editor_pid(self):
        stock = fixture(self.home / "Original.app", linked=(False, False))
        unrelated = self.parent / "SpliceKit.app/Contents/MacOS/SpliceKit"
        controls = [f"1 {stock}", f"2 {unrelated}"]
        self.assertEqual(deploy.active_consumers(self.parent, controls), {})
        for executable in (self.app / deploy.FRAMEWORK / "Versions/A/Resources/parakeet-transcriber",
                           self.app / "Contents/Helpers/other",
                           self.pending / "0/previous/Contents/Helpers/other",
                           self.shared / "whisper-transcriber",
                           self.home / deploy.SUPPORT / "tools/whisper-transcriber",
                           self.home / "Library/Caches/SpliceKit/tools/parakeet-transcriber"):
            with self.subTest(path=executable):
                running = deploy.active_consumers(self.parent, controls + [f"  302 {executable}"])
                self.assertEqual(running, {302: executable})
                self.assertFalse(deploy.matches_consumer(self.app, running[302]))
                self.consumers.return_value = running
                for allow_running in (True, False):
                    with self.assertRaises(RuntimeError):
                        deploy.select(self.parent, requested=self.app, allow_running=allow_running)
                self.assert_preserved()
        self.consumers.return_value = {}
        with patch.object(deploy, "sign_app"):
            deploy.deploy(self.parent, self.args)
        self.assertEqual(self.tool.read_text(), "new payload")

    def test_sign_copy_timeout_and_relaunch_failures_precede_publication(self):
        for failure in (OSError("disk full"), subprocess.TimeoutExpired("copy", 10)):
            with patch.object(deploy, "copy_app", side_effect=failure), self.assertRaises(type(failure)):
                deploy.deploy(self.parent, self.args)
            self.assert_preserved()
        with patch.object(deploy.subprocess, "run", side_effect=[
                subprocess.CompletedProcess([], 0, stdout=""), subprocess.CalledProcessError(1, "codesign")]), \
                self.assertRaises(subprocess.CalledProcessError):
            deploy.deploy(self.parent, self.args)
        self.assert_preserved()
        with patch.object(deploy, "sign_app"):
            self.consumers.side_effect = [{}, {}, {301: self.app}]
            with self.assertRaisesRegex(RuntimeError, "started"):
                deploy.deploy(self.parent, self.args)
        self.assert_preserved()
        self.assertFalse(self.pending.exists())

    def test_replaced_destination_and_recovery_appearing_during_staging_block_publication(self):
        old = self.parent / "moved.app"

        def replace(*_):
            self.app.rename(old)
            fixture(self.app)
        with patch.object(deploy, "sign_app", side_effect=replace), self.assertRaisesRegex(RuntimeError, "changed"):
            deploy.deploy(self.parent, self.args)
        self.assertEqual(deploy.managed_identity(old), self.saved)
        self.assertEqual(self.tool.read_text(), "prior helper")
        self.args.expected = json.dumps(deploy.managed_identity(self.app))
        record = deploy.recovery_path(self.app)
        with patch.object(deploy, "sign_app", side_effect=lambda *_: record.write_text("keep")), \
                self.assertRaisesRegex(RuntimeError, "pending"):
            deploy.deploy(self.parent, self.args)
        self.assertEqual(record.read_text(), "keep")
        self.assertEqual(self.tool.read_text(), "prior helper")

    def test_interrupted_fallback_restores_originals_and_retry_keeps_custom_files(self):
        original = deploy.move

        def fail_app(source, target, *, swap=False):
            if swap:
                raise OSError(errno.ENOTSUP, "No swap")
            if target == self.app and source.name == self.app.name:
                raise OSError("failed to publish")
            original(source, target)
        with patch.object(deploy, "sign_app"), patch.object(deploy, "move", side_effect=fail_app), \
                self.assertRaisesRegex(OSError, "failed to publish"):
            deploy.deploy(self.parent, self.args)
        self.assert_preserved()
        self.assertFalse(self.pending.exists())
        with patch.object(deploy, "sign_app"):
            deploy.deploy(self.parent, self.args)
        self.assertNotEqual(deploy.managed_identity(self.app), self.saved)
        self.assertEqual(self.tool.read_text(), "new payload")
        self.assertTrue((self.shared / "yt-dlp").samefile(self.bin / "yt-dlp"))
        self.assertEqual((self.scripts / "examples/audio_ducking.lua").read_text(), "old custom script")
        self.assertEqual((self.scripts / "lib/skutil.lua").read_text(), "old custom helper")
        for relative in ("examples/audio_ducking_4_1.lua", "lib/skducking_4_1.lua"):
            self.assertEqual((self.scripts / relative).read_bytes(), (ROOT / "Lua Scripts" / relative).read_bytes())

    def model_move(self, fallback):
        """Choose the replacement style independently of the fixture volume."""
        exclusive = deploy.move

        def move(source, target, *, swap=False):
            if not swap:
                return exclusive(source, target)
            if fallback:
                raise OSError(errno.ENOTSUP, "No swap")
            temporary = self.home / "swap"
            source.rename(temporary)
            target.rename(source)
            temporary.rename(target)
        return move

    resource = Path("Contents/PlugIns/Other.bundle/Contents/Resources/version")

    def check_app_revision(self, phase, *, atomic=False, fallback=False):
        nested = self.app / self.resource
        nested.parent.mkdir(parents=True)
        nested.write_bytes(b"prior")
        move = self.model_move(fallback)
        cleanup = deploy.Publication.cleanup

        def edit(path):
            before = path.stat()
            if atomic:
                replacement = self.home / "editor-save"
                replacement.write_bytes(b"saved")
                replacement.replace(path)
            else:
                path.write_bytes(b"saved")
            os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns))
            self.assertEqual(os.path.samestat(before, path.stat()), not atomic)

        def sign(*_):
            if phase == "prepare":
                edit(nested)
                self.assertEqual(deploy.managed_identity(self.app), self.saved)

        def race(source, target, *, swap=False):
            if phase == "rollback-cleanup" and swap and target == self.app:
                raise OSError("injected publication failure")
            if phase == "move" and ((not fallback and swap and target == self.app) or
                                    (fallback and source == self.app)):
                edit(nested)
            move(source, target, swap=swap)
            if source == self.pending and phase == "retire":
                slot = target / str(len(json.loads((target / "plan.json").read_text())) - 1)
                edit(slot / ("previous" if fallback else self.app.name) / self.resource)

        def clean(transaction):
            if phase in ("cleanup", "rollback-cleanup"):
                slot = transaction.folder / str(len(transaction.items) - 1)
                edit(slot / ("previous" if fallback else self.app.name) / self.resource)
            cleanup(transaction)

        with patch.object(deploy, "sign_app", side_effect=sign), patch.object(deploy, "move", side_effect=race), \
                patch.object(deploy.Publication, "cleanup", clean):
            if phase == "ordinary":
                deploy.deploy(self.parent, self.args)
                self.assertEqual(nested.read_bytes(), b"prior")
                self.assertNotEqual(deploy.managed_identity(self.app), self.saved)
                self.assertEqual(self.tool.read_text(), "new payload")
                self.assertFalse(list(self.parent.glob(".SpliceKit-deploy-*")))
                return
            with self.assertRaisesRegex(RuntimeError, "changed") as failure:
                deploy.deploy(self.parent, self.args)
        # An automatic rollback can also keep an independent Lua writer archive.
        retained, = (p for p in self.parent.glob(".SpliceKit-deploy-*")
                     if not p.name.startswith(".SpliceKit-deploy-recovered-"))
        self.assertIn(str(retained), str(failure.exception))
        if phase == "prepare":
            self.assert_preserved()
            self.assertFalse(self.pending.exists())
            self.assertEqual(nested.read_bytes(), b"saved")
            self.assertEqual((retained / self.app.name / self.resource).read_bytes(), b"prior")
            return
        self.assertEqual(retained, self.pending)
        plan = json.loads((self.pending / "plan.json").read_text())
        self.assertTrue(plan[-1]["original"].startswith("app:"))
        self.assertTrue(plan[-1]["payload"].startswith("app:"))
        slot = self.pending / str(len(plan) - 1)
        displaced = slot / ("previous" if fallback else self.app.name) / self.resource
        incoming = nested if nested.exists() else slot / self.app.name / self.resource
        self.assertEqual(displaced.read_bytes(), b"saved")
        self.assertEqual(incoming.read_bytes(), b"prior")
        with deploy.install_lock(self.parent) as verify, self.assertRaisesRegex(RuntimeError, "changed"):
            deploy.restore(self.parent, verify)
        self.assertEqual(displaced.read_bytes(), b"saved")
        self.assertEqual(incoming.read_bytes(), b"prior")
        self.assertTrue(self.pending.is_dir())

    def test_nested_resource_edit_after_copy_preserves_signed_and_live_trees(self):
        self.check_app_revision("prepare")

    def test_nested_atomic_save_after_copy_preserves_signed_and_live_trees(self):
        self.check_app_revision("prepare", atomic=True)

    @contextmanager
    def observe_native_retry(self):
        if publisher_witness.FILESYSTEM not in os.environ:
            yield
            return
        witness = publisher_witness.PublisherWitness(self, "deploy", self.home, b"new payload")
        live = os.fsencode(self.tool)

        def observe(result, function, args):
            saved = ctypes.get_errno()
            try:
                if live in args[:2] and witness.record(*args, result, saved if result else 0):
                    witness.report()
                return result
            finally:
                ctypes.set_errno(saved)

        def load(*args, **kwargs):
            library = ctypes.CDLL(*args, **kwargs)
            library.renamex_np.errcheck = observe
            return library

        # Only this publisher's library lookup changes. The original move
        # calls the real symbol and receives its unchanged result and errno.
        tracked = SimpleNamespace(CDLL=load, get_errno=ctypes.get_errno)
        with patch.object(deploy, "ctypes", tracked):
            yield
        witness.check_result()

    def test_added_resource_after_copy_survives_clean_retry(self):
        added = self.app / "Contents/Resources/local"

        def sign(*_):
            added.parent.mkdir(exist_ok=True)
            added.write_bytes(b"unrelated")

        with patch.object(deploy, "sign_app", side_effect=sign), self.assertRaisesRegex(RuntimeError, "changed"):
            deploy.deploy(self.parent, self.args)
        self.assert_preserved()
        self.assertFalse(self.pending.exists())
        self.assertEqual(added.read_bytes(), b"unrelated")
        retained, = self.parent.glob(".SpliceKit-deploy-*")
        self.assertFalse((retained / self.app.name / added.relative_to(self.app)).exists())
        with patch.object(deploy, "sign_app"), self.observe_native_retry():
            deploy.deploy(self.parent, self.args)
        self.assertEqual(added.read_bytes(), b"unrelated")
        self.assertEqual(self.tool.read_text(), "new payload")
        self.assertTrue(retained.is_dir())

    def test_swap_checks_displaced_resource_after_in_place_save(self):
        self.check_app_revision("move")

    def test_swap_checks_displaced_resource_after_atomic_save(self):
        self.check_app_revision("move", atomic=True)

    def test_fallback_checks_displaced_resource_after_in_place_save(self):
        self.check_app_revision("move", fallback=True)

    def test_fallback_checks_displaced_resource_after_atomic_save(self):
        self.check_app_revision("move", atomic=True, fallback=True)

    def test_swap_retirement_preserves_late_nested_edit_and_journal(self):
        self.check_app_revision("retire")

    def test_fallback_retirement_preserves_late_nested_edit_and_journal(self):
        self.check_app_revision("retire", atomic=True, fallback=True)

    def test_nested_edit_at_final_cleanup_retains_both_editor_trees(self):
        self.check_app_revision("cleanup", fallback=True)

    def test_nested_edit_at_rollback_cleanup_retains_withdrawn_tree(self):
        self.check_app_revision("rollback-cleanup", atomic=True)

    def test_automatic_rollback_refuses_a_plan_that_lost_its_editor_revisions(self):
        move = self.model_move(False)
        plan_path = self.pending / "plan.json"

        def drop_revisions(source, target, *, swap=False):
            if swap and target == self.app:
                plan = json.loads(plan_path.read_text())
                del plan[-1]["original"], plan[-1]["payload"]
                plan_path.write_text(json.dumps(plan))
                raise OSError("injected publication failure")
            move(source, target, swap=swap)

        with patch.object(deploy, "sign_app"), patch.object(deploy, "move", side_effect=drop_revisions), \
                self.assertRaisesRegex(RuntimeError, "deployment record changed"):
            deploy.deploy(self.parent, self.args)
        self.assertEqual(deploy.managed_identity(self.app), self.saved)
        slot = self.pending / str(len(json.loads(plan_path.read_text())) - 1)
        self.assertTrue((slot / self.app.name / deploy.BINARY).is_file())
        self.assertEqual(self.tool.read_text(), "new payload")

    def test_unchanged_nested_resource_survives_swap(self):
        self.check_app_revision("ordinary")

    def test_unchanged_nested_resource_survives_fallback(self):
        self.check_app_revision("ordinary", fallback=True)

    def test_recovery_verifies_signed_tree_before_restoring_vacant_app(self):
        move = self.model_move(True)

        def stop(source, target, *, swap=False):
            # Let the unsupported swap reach the exclusive fallback. Fail both
            # the final promotion and its attempted compensation.
            if not swap and target == self.app:
                raise OSError("offline")
            move(source, target, swap=swap)

        with patch.object(deploy, "sign_app"), patch.object(deploy, "move", side_effect=stop), \
                self.assertRaisesRegex(RuntimeError, "recover-deploy"):
            deploy.deploy(self.parent, self.args)
        plan = json.loads((self.pending / "plan.json").read_text())
        slot = self.pending / str(len(plan) - 1)
        resource = slot / self.app.name / deploy.FRAMEWORK / "Versions/A/Resources/Lua-LICENSE.txt"
        original = resource.read_bytes()
        resource.write_bytes(b"later change")
        with deploy.install_lock(self.parent) as verify, self.assertRaisesRegex(RuntimeError, "changed"):
            deploy.restore(self.parent, verify)
        self.assertFalse(self.app.exists())
        self.assertEqual(resource.read_bytes(), b"later change")
        self.assertEqual((slot / "previous/prior").read_text(), "prior installation")
        resource.write_bytes(original)
        with deploy.install_lock(self.parent) as verify:
            archive = deploy.restore(self.parent, verify)
        self.assertEqual((archive / resource.relative_to(self.pending)).read_bytes(), original)
        self.assert_preserved()

    def check_late_consumer(self, phase, *, fallback=False):
        move = self.model_move(fallback)
        helper = self.shared / "whisper-transcriber"
        helper.write_text("old reader")
        incoming = self.root / "build" / helper.name
        incoming.write_text("new reader")
        incoming.chmod(0o700)
        resource = self.shared / "Tokenizer.bundle/version"
        resource.parent.mkdir()
        resource.write_text("old data")
        bundle = self.root / "build" / resource.parent.name
        bundle.mkdir()
        (bundle / "version").write_text("new data")
        self.args.tool.extend([incoming, bundle])
        first_script = self.scripts / "lib/skducking_4_1.lua"
        helper_revision = []

        def race(source, target, *, swap=False):
            if phase.startswith("reverse") and target == self.app:
                raise OSError("could not promote editor")
            move(source, target, swap=swap)
            if ((phase == "second" and target == self.tool)
                    or (phase == "tool-gap" and source == self.tool)
                    or (phase in ("app-gap", "embedded-gap") and source == self.app)
                    or (phase == "final" and target == self.app)
                    or (phase == "retired" and source == self.pending)
                    or (phase == "reverse" and source == first_script)
                    or (phase == "reverse-gap" and source == helper and target.name == helper.name)):
                # A process starts at this boundary and continues to use its
                # version of the resource until after the publisher exits.
                busy = helper
                if phase == "embedded-gap":
                    busy = target / deploy.FRAMEWORK / "Versions/A/Resources/parakeet-transcriber"
                if phase == "reverse-gap":
                    busy = self.tool
                self.consumers.return_value = {307: busy}
                helper_revision.append((busy, resource.read_text()))

        with patch.object(deploy, "sign_app"), patch.object(deploy, "move", side_effect=race), \
                self.assertRaisesRegex(RuntimeError, "recover-deploy") as failure:
            deploy.deploy(self.parent, self.args)
        self.assertIn(str(self.pending), str(failure.exception))
        self.assertTrue((self.pending / "plan.json").is_file())
        (busy, version), = helper_revision
        self.assertEqual(resource.read_text(), version)
        if phase in ("second", "tool-gap"):
            self.assertEqual(helper.read_text(), "old reader")
            self.assertEqual(version, "old data")
        elif phase == "reverse-gap":
            self.assertFalse(helper.exists())
            self.assertEqual(self.tool.read_text(), "new payload")
        else:
            self.assertEqual(helper.read_text(), "new reader")
            self.assertEqual(version, "new data")
        if phase == "tool-gap":
            self.assertFalse(self.tool.exists())
        if phase == "embedded-gap":
            self.assertFalse(self.app.exists())
            self.assertIn(self.pending, busy.parents)
        elif phase in ("final", "retired"):
            self.assertNotEqual(deploy.managed_identity(self.app), self.saved)
        else:
            self.assertEqual(deploy.managed_identity(self.app), self.saved)
        with deploy.install_lock(self.parent) as verify, self.assertRaisesRegex(RuntimeError, "Close"):
            deploy.restore(self.parent, verify)
        self.assertEqual(resource.read_text(), version)
        self.consumers.return_value = {}
        with patch.object(deploy, "move", side_effect=move), deploy.install_lock(self.parent) as verify:
            archive = deploy.restore(self.parent, verify)
        self.assertTrue((archive / "plan.json").is_file())
        self.assert_preserved()
        self.assertEqual(helper.read_text(), "old reader")
        self.assertEqual(resource.read_text(), "old data")
        self.assertFalse(self.pending.exists())
        with patch.object(deploy, "sign_app"), patch.object(deploy, "move", side_effect=move):
            deploy.deploy(self.parent, self.args)
        self.assertEqual(helper.read_text(), "new reader")
        self.assertEqual(resource.read_text(), "new data")
        self.assertFalse(self.pending.exists())

    def test_busy_before_second_tool_stops_swap(self):
        self.check_late_consumer("second")

    def test_busy_before_second_tool_stops_fallback(self):
        self.check_late_consumer("second", fallback=True)

    def test_busy_in_exclusive_tool_gap_stops_final_rename(self):
        self.check_late_consumer("tool-gap", fallback=True)

    def test_busy_in_exclusive_editor_gap_restores_only_vacant_editor(self):
        self.check_late_consumer("app-gap", fallback=True)

    def test_process_inside_displaced_app_defers_even_editor_restoration(self):
        self.check_late_consumer("embedded-gap", fallback=True)

    def test_busy_after_editor_swap_defers_retirement(self):
        self.check_late_consumer("final")

    def test_busy_after_exclusive_editor_promotion_defers_retirement(self):
        self.check_late_consumer("final", fallback=True)

    def test_busy_during_retirement_restores_journal(self):
        self.check_late_consumer("retired")

    def test_busy_during_swap_rollback_preserves_remaining_resources(self):
        self.check_late_consumer("reverse")

    def test_busy_during_fallback_rollback_preserves_remaining_resources(self):
        self.check_late_consumer("reverse", fallback=True)

    def test_busy_in_reverse_exclusive_gap_resumes_from_withdrawn_tool(self):
        self.check_late_consumer("reverse-gap", fallback=True)

    def check_script_conflict(self, mode):
        original = deploy.move
        script = self.scripts / "lib/skducking_4_1.lua"
        incoming = (self.root / "Lua Scripts/lib/skducking_4_1.lua").read_bytes()
        edited = b"x" * len(incoming)

        def fail_after_promotion(source, target, *, swap=False):
            if target == self.app and source.name == self.app.name:
                self.assertEqual(script.read_bytes(), incoming)
                if mode == "atomic":
                    replacement = self.home / "saved"
                    replacement.write_bytes(edited)
                    replacement.replace(script)
                elif mode == "in-place":
                    script.write_bytes(edited)
                raise OSError("app move failed")
            original(source, target, swap=swap)
            if mode == "during-rollback" and source == script:
                target.write_bytes(edited)

        with patch.object(deploy, "sign_app"), patch.object(deploy, "move", side_effect=fail_after_promotion), \
                self.assertRaisesRegex(RuntimeError, "skducking_4_1.lua"):
            deploy.deploy(self.parent, self.args)
        self.assert_preserved()
        self.assertEqual(script.read_bytes(), edited)
        self.assertTrue((self.pending / "plan.json").is_file())
        self.assertIn(incoming, [p.read_bytes() for p in self.pending.glob("*/.incoming-script")])
        with self.assertRaisesRegex(RuntimeError, "recovery"):
            deploy.check_pending(self.parent)
        with deploy.install_lock(self.parent) as verify, self.assertRaisesRegex(RuntimeError, "Changed script"):
            deploy.restore(self.parent, verify)
        self.assertEqual(script.read_bytes(), edited)
        saved = self.home / "edited.lua"
        script.rename(saved)
        with deploy.install_lock(self.parent) as verify:
            archive = deploy.restore(self.parent, verify)
        self.assertIn(incoming, [p.read_bytes() for p in archive.glob("*/.incoming-script")])
        deploy.check_pending(self.parent)
        with patch.object(deploy, "sign_app"):
            deploy.deploy(self.parent, self.args)
        self.assertEqual(script.read_bytes(), incoming)
        self.assertEqual(saved.read_bytes(), edited)

    def test_atomic_save_after_script_promotion_blocks_rollback_cleanup(self):
        self.check_script_conflict("atomic")

    def test_same_size_edit_after_script_promotion_blocks_rollback_cleanup(self):
        self.check_script_conflict("in-place")

    def test_edit_during_reverse_move_remains_recoverable(self):
        self.check_script_conflict("during-rollback")

    def check_companion_race(self, fallback, rollback):
        original = deploy.move
        displaced = self.home / "displaced"
        changed = b"unrelated user tool"
        def race(source, target, *, swap=False):
            if rollback and target == self.app:
                raise OSError("app move failed")
            if swap and fallback:
                raise OSError(errno.ENOTSUP, "No swap")
            if (swap and target == self.tool) or (fallback and source == self.tool):
                reversing = source.name == self.tool.name and (target.name == self.tool.name if fallback
                                                               else source.read_text() == "prior helper")
                if reversing == rollback:
                    self.tool.rename(displaced)
                    self.tool.write_bytes(changed)
            if swap:
                # Model a swap even on test volumes without renamex_np.
                temporary = self.home / "swap"
                source.rename(temporary)
                target.rename(source)
                temporary.rename(target)
            else:
                original(source, target)

        with patch.object(deploy, "sign_app"), patch.object(deploy, "move", side_effect=race), \
                self.assertRaisesRegex(RuntimeError, "Rollback needs attention"):
            deploy.deploy(self.parent, self.args)
        self.assertTrue((self.pending / "plan.json").is_file())
        self.assertEqual(deploy.managed_identity(self.app), self.saved)
        self.assertEqual(displaced.read_text(), "new payload" if rollback else "prior helper")
        self.assertIn(changed, [path.read_bytes() for path in self.pending.glob("0/*") if path.is_file()])
        with self.assertRaisesRegex(RuntimeError, "recovery"):
            deploy.check_pending(self.parent)

    def test_swapped_companion_is_checked_after_publication(self):
        self.check_companion_race(False, False)

    def test_displaced_companion_is_checked_during_fallback_publication(self):
        self.check_companion_race(True, False)

    def test_swapped_companion_is_checked_after_rollback(self):
        self.check_companion_race(False, True)

    def test_withdrawn_companion_is_checked_during_fallback_rollback(self):
        self.check_companion_race(True, True)

    def test_failed_rollback_keeps_marker_and_recoverable_originals(self):
        original = deploy.move

        def fail_publish_and_restore(source, target, *, swap=False):
            if swap:
                raise OSError(errno.ENOTSUP, "No swap")
            if target == self.app:
                raise OSError("unavailable")
            original(source, target)

        with patch.object(deploy, "sign_app"), patch.object(deploy, "move", side_effect=fail_publish_and_restore), \
                self.assertRaisesRegex(RuntimeError, "recover-deploy"):
            deploy.deploy(self.parent, self.args)
        self.assertTrue((self.pending / "plan.json").is_file())
        self.assertFalse(self.app.exists())
        with self.assertRaises(RuntimeError):
            deploy.select(self.parent)
        with deploy.install_lock(self.parent) as verify:
            archive = deploy.restore(self.parent, verify)
        self.assertTrue(archive.is_dir())
        self.assertFalse(self.pending.exists())
        self.assert_preserved()

    def test_all_patcher_records_and_unexpected_lock_links_are_preserved(self):
        decomposed = self.parent / "E\u0301dition 版本.app"
        self.assertEqual(deploy.recovery_path(self.app), deploy.recovery_path(decomposed))
        self.assertTrue(deploy.matches_consumer(self.app, next(self.parent.glob("*.app"))))
        self.assertEqual(deploy.matches_consumer(self.app, decomposed), decomposed.exists())
        self.assertFalse(deploy.matches_consumer(self.app, None))
        for path in (self.parent / ".SpliceKit-install-pending", deploy.recovery_path(self.app), self.pending):
            path.symlink_to("absent")
            with self.assertRaises(RuntimeError):
                deploy.deploy(self.parent, self.args)
            self.assertTrue(path.is_symlink())
            path.unlink()
        lock = self.parent / ".splicekit-install.lock"
        other = self.parent / "protected"
        os.link(lock, other)
        with self.assertRaises(RuntimeError):
            with deploy.install_lock(self.parent):
                self.fail("multiply linked lock was accepted")
        self.assertTrue(other.samefile(lock))
        self.assert_preserved()

    def run_make(self, goal, handoff=None):
        # Run the real recipe with prebuilt, inert payloads. The interpreter
        # wrapper substitutes every external command in the child publisher.
        runner = self.root / "publisher_fixture.py"
        runner.write_text("""
import runpy, shutil, subprocess, sys
from unittest.mock import patch

def run(cmd, **kw):
    if cmd[0] == '/usr/bin/ditto':
        shutil.copytree(cmd[1], cmd[2], symlinks=True)
    elif cmd[0] == '/usr/bin/open':
        with open('opened', 'w') as file:
            file.write(cmd[1])
    elif cmd[0] not in ('/usr/bin/security', '/usr/bin/codesign', '/bin/ps'):
        raise AssertionError(cmd)
    return subprocess.CompletedProcess(cmd, 0, stdout='', stderr='')

with patch.object(subprocess, 'run', side_effect=run):
    sys.argv.pop(0)
    runpy.run_path(sys.argv[0], run_name='__main__')
""")
        wrapper = self.root / "publisher"
        wrapper.write_text('#!/bin/sh\nexec "$PYTHON_FIXTURE" -I publisher_fixture.py "$@"\n')
        wrapper.chmod(0o700)
        env = dict(HOME=str(self.home), PATH=str(self.bin) + ":/usr/bin:/bin", PYTHON_FIXTURE=sys.executable,
                   TMPDIR=str(self.home), LC_CTYPE="UTF-8")
        if handoff:
            env.update({key: handoff[key] for key in ("SPLICEKIT_DEPLOY_APP", "SPLICEKIT_DEPLOY_EXPECTED")})
        return RUN(["/usr/bin/make", "-f", "Scripts/Makefile", goal, "DEPLOY_INPUTS=",
                               "DEPLOY_PYTHON=./publisher", "SWIFT_TOOLS=build/beat-detector", f"MODDED_APP={self.app}"],
                              cwd=self.root, env=env, capture_output=True, text=True, timeout=30)

    def test_direct_deploy_rechecks_the_desired_copy_and_does_not_launch(self):
        result = self.run_make("deploy")
        self.assertEqual(result.returncode, 0, result.stderr)
        mixer = self.app / deploy.FRAMEWORK / "Resources/RolesBasedMixer"
        self.assertEqual((mixer / "LICENSE").read_text(), "mixer license")
        self.assertEqual((mixer / "manual/index.html").read_text(), "mixer help")
        self.assertEqual((mixer / "manual/hardware.html").read_text(), "hardware guide")
        self.assertFalse((self.root / "opened").exists())
        self.assertEqual(self.tool.read_text(), "new payload")
        result = self.run_make("launch", {"SPLICEKIT_DEPLOY_APP": str(self.app),
                                          "SPLICEKIT_DEPLOY_EXPECTED": json.dumps(self.saved)})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("changed during the build", result.stderr)
        self.assertFalse((self.root / "opened").exists())

    def test_mcp_releases_lock_for_make_publisher_and_checks_the_relaunched_pid(self):
        server = load_server_module()
        launched = self.root / "opened"

        def processes(command, **options):
            if command[0] == "make":
                self.assertEqual(command[-1], "launch")
                return self.run_make(command[-1], options["env"])
            self.assertEqual(command[0], "/bin/ps")
            stdout = f"  404 {self.binary}\n" if launched.exists() else ""
            return subprocess.CompletedProcess(command, 0, stdout=stdout)
        with patch.object(subprocess, "run", side_effect=processes), patch("time.sleep"), \
                patch.object(server.bridge, "call", return_value={"pid": 404}):
            result = server.deploy_and_restart()
        self.assertIn("Bridge connected", result)
        self.assertTrue(Path(launched.read_text()).samefile(self.app))
        self.assertEqual(self.tool.read_text(), "new payload")

    def test_real_make_recipe_preserves_user_helpers_and_obeys_cross_process_lock(self):
        custom = self.shared / "ffmpeg"
        custom.write_text("user helper")
        (self.shared / "yt-dlp").symlink_to("gone")
        (self.shared / "ffprobe").mkdir()
        result = self.run_make("url-import-tools")
        self.assertEqual(result.returncode, 0, result.stderr)
        with deploy.install_lock(self.parent):
            inode = deploy.identity(self.parent / ".splicekit-install.lock")
            blocked = self.run_make("launch")
            self.assertNotEqual(blocked.returncode, 0)
            self.assertIn("retry", blocked.stderr)
            self.assertFalse((self.root / "opened").exists())
            self.assertEqual(self.tool.read_text(), "prior helper")
        result = self.run_make("launch")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(Path((self.root / "opened").read_text()).samefile(self.app))
        self.assertEqual(deploy.identity(self.parent / ".splicekit-install.lock"), inode)
        self.assertEqual(custom.read_text(), "user helper")
        self.assertEqual(os.readlink(self.shared / "yt-dlp"), "gone")
        self.assertTrue((self.shared / "ffprobe").is_dir())
        self.assertEqual(self.tool.read_text(), "new payload")
