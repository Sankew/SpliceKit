"""Script the monitor entirely in memory except for disposable crash reports."""
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

if __package__:
    from .deploy_support import deploy, fixture
else:
    from deploy_support import deploy, fixture

spec = importlib.util.spec_from_file_location(
    "watchdog", Path(__file__).resolve().parents[1] / "Tools" / "splicekit-watchdog.py")
watchdog = importlib.util.module_from_spec(spec)
spec.loader.exec_module(watchdog)


class WatchdogTests(unittest.TestCase):
    def test_heartbeat_matches_reply_and_recovers_after_broken_response(self):
        client = watchdog.BridgeClient()
        client.sock = sock = Mock()
        sock.recv.side_effect = [b'{"method":"event"}\n{"id":3,"result":{}}\n{"id":',
                                 b'1,"result":{"alive":true,"pid":6}}\ninvalid\n']
        self.assertEqual(client.call("bridge.alive"), {"alive": True, "pid": 6})
        self.assertIn("error", client.call("async.status"))
        sock.close.assert_called_once()
        self.assertIsNone(client.sock)

    def monitor(self, heartbeat, crash_pid):
        with tempfile.TemporaryDirectory(prefix="Clips 音 ") as tmp:
            directory = Path(tmp)
            if crash_pid is not None:
                (directory / "Final Cut Pro-test.ips").write_text('{}\n' + json.dumps({"pid": crash_pid}))
            client = Mock()
            offline = {"error": "unreachable"}
            client.call.side_effect = ([{"alive": True, "pid": 42}, {"in_flight": [{"method": "test"}]}]
                                       if heartbeat else []) + [offline] * 3
            clock = Mock()
            clock.time.side_effect = range(1, 100, 20)
            clock.sleep.side_effect = [None] * (3 if heartbeat else 2) + [KeyboardInterrupt()]
            with patch.object(watchdog, "REPORT_DIR", directory), \
                    patch.object(watchdog, "DIAGNOSTIC_REPORT_DIR", directory), \
                    patch.object(watchdog, "time", clock), \
                    patch.object(watchdog, "BridgeClient", return_value=client), \
                    patch.object(watchdog, "relaunch_fcp") as launch, patch("builtins.print"):
                self.assertEqual(watchdog.main(["--relaunch-fcp"]), 0)
            return [json.loads(p.read_text()) for p in directory.glob("crash_*.json")], launch.call_count

    def test_relaunch_uses_crashed_edition_and_respects_pending_recovery(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(Path, "home", return_value=Path(tmp)), \
                patch("subprocess.run", return_value=Mock(stdout="", returncode=0)) as run:
            parent = Path(tmp) / "Applications/SpliceKit"
            fixture(parent / "Final Cut Pro.app")
            creator = parent / "Creator 版本.app"
            executable = fixture(creator, "creator")
            self.assertFalse(watchdog.relaunch_fcp())
            self.assertTrue(watchdog.relaunch_fcp(str(executable)))
            self.assertEqual(run.call_args.args[0], ["/usr/bin/open", str(creator)])
            (parent / deploy.PENDING).mkdir()
            run.reset_mock()
            self.assertFalse(watchdog.relaunch_fcp(str(executable)))
            run.assert_not_called()

    def test_never_relaunch_for_initial_outage_stall_or_unrelated_crash(self):
        for live, pid in ((False, 42), (True, None), (True, 54)):
            with self.subTest(live=live, pid=pid):
                self.assertEqual(self.monitor(live, pid), ([], 0))

    def test_single_report_and_single_relaunch_after_matching_crash(self):
        reports, launches = self.monitor(True, 42)
        self.assertEqual((len(reports), launches), (1, 1))
        self.assertEqual(reports[0]["in_flight_at_miss"]["method"], "test")
        self.assertEqual(reports[0]["crash"]["pid"], 42)
