"""Exercise deployment decisions without building, opening or quitting applications."""
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

if __package__:
    from .mcp_support import load_server_module
else:
    from mcp_support import load_server_module


class DeployTests(unittest.TestCase):
    def setUp(self):
        self.server = load_server_module()
        home = tempfile.TemporaryDirectory(prefix="SpliceKit tests 版本 ")
        self.addCleanup(home.cleanup)
        self.home = Path(home.name)
        self.app = self.home / "Applications/SpliceKit/Final Cut Pro.app"
        self.binary = self.app / "Contents/MacOS/Final Cut Pro"
        self.other = "  101 /Applications/Final Cut Pro.app/Contents/MacOS/Final Cut Pro\n"
        for target, kwargs in [
            ("pathlib.Path.home", {"return_value": self.home}),
            ("subprocess.Popen", {"side_effect": AssertionError("unexpected process")}),
            ("time.sleep", {}),
        ]:
            mock = patch(target, **kwargs)
            mock.start()
            self.addCleanup(mock.stop)
        runner = patch("subprocess.run")
        self.run_process = runner.start()
        self.addCleanup(runner.stop)
        rpc = patch.object(self.server.bridge, "call")
        self.rpc = rpc.start()
        self.addCleanup(rpc.stop)

    def install_fixture(self):
        self.binary.parent.mkdir(parents=True)
        self.binary.touch()

    def processes(self, *pids):
        listing = self.other + "".join(f"  {pid} {self.binary}\n" for pid in pids)
        return subprocess.CompletedProcess([], 0, stdout=listing)

    def test_absent_copy_does_nothing(self):
        self.assertIn("Error:", self.server.deploy_and_restart())
        self.run_process.assert_not_called()
        self.rpc.assert_not_called()

    def test_mismatched_bridge_never_quits_or_deploys(self):
        self.install_fixture()
        self.run_process.return_value = self.processes(202)
        self.rpc.return_value = {"pid": 303}
        self.assertIn("cannot verify", self.server.deploy_and_restart())
        self.assertEqual(self.run_process.call_count, 1)
        self.rpc.assert_called_once_with("system.version")

    def test_only_verified_copy_is_asked_to_quit_once(self):
        self.install_fixture()
        self.run_process.side_effect = [self.processes(202), self.processes(),
                                        subprocess.CompletedProcess([], 0), self.processes(404)]
        self.rpc.side_effect = [{"pid": 202}, {"error": "connection closed"}, {"pid": 404}]
        result = self.server.deploy_and_restart(skip_build=True)
        self.assertIn("Bridge connected", result)
        self.assertEqual(self.rpc.call_args_list[1].kwargs["selector"], "terminate:")
        self.assertEqual(self.rpc.call_args_list[1].kwargs["target"], "NSApplication")
        self.assertEqual([c.args[0][0] for c in self.run_process.call_args_list],
                         ["/bin/ps", "/bin/ps", "/usr/bin/open", "/bin/ps"])
        self.assertEqual(self.run_process.call_args_list[2].args[0][-1], str(self.app))

    def test_failed_build_and_launch_are_reported(self):
        self.install_fixture()
        for skip_build in (False, True):
            self.run_process.side_effect = [self.processes(), subprocess.CompletedProcess([], 2, "", "fixture failed")]
            with self.subTest(skip_build=skip_build):
                self.assertIn("fixture failed", self.server.deploy_and_restart(skip_build=skip_build))
                self.rpc.assert_not_called()

    def test_deploy_waits_for_exit_and_keeps_the_verified_edition(self):
        self.install_fixture()
        self.run_process.side_effect = [self.processes(202), self.processes(202), self.processes(),
                                        subprocess.CompletedProcess([], 0), subprocess.CompletedProcess([], 0),
                                        self.processes(404)]
        self.rpc.side_effect = [{"pid": 202}, {}, {"pid": 404}]
        self.assertIn("Bridge connected", self.server.deploy_and_restart())
        commands = [call.args[0] for call in self.run_process.call_args_list]
        self.assertEqual([command[0] for command in commands],
                         ["/bin/ps", "/bin/ps", "/bin/ps", "make", "/usr/bin/open", "/bin/ps"])
        self.assertIn(f"MODDED_APP={self.app}", commands[3])

    def test_pending_save_dialog_prevents_deployment(self):
        self.install_fixture()
        self.run_process.return_value = self.processes(202)
        self.rpc.side_effect = [{"pid": 202}, {}]
        with patch("time.monotonic", side_effect=[0, 11]):
            self.assertIn("did not quit", self.server.deploy_and_restart())
        self.assertEqual([call.args[0][0] for call in self.run_process.call_args_list], ["/bin/ps", "/bin/ps"])
