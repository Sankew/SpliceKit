"""Exercise the live CLI parsers and transport with no running editor."""
import io
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

if __package__:
    from .live import bridge_rpc, test_ai_command as ai, test_mcp_endpoints as endpoints
else:
    from live import bridge_rpc, test_ai_command as ai, test_mcp_endpoints as endpoints


class LiveHarnessTests(unittest.TestCase):
    def test_mixed_events_and_disconnect(self):
        with patch("socket.create_connection") as connect:
            sock = connect.return_value.__enter__.return_value
            sock.makefile.return_value.__enter__.side_effect = [
                io.BytesIO(b'{"method":"event"}\n{"id":2,"result":{}}\n{"id":1,"result":{"pid":6}}\n'),
                io.BytesIO(b'{"method":"event"}\n')]
            self.assertEqual(bridge_rpc.checked_result(bridge_rpc.rpc("system.version")), {"pid": 6})
            with self.assertRaises(ConnectionError):
                bridge_rpc.rpc("system.version")

    def test_action_plan_pins_engine_and_query_errors_exit(self):
        with patch.object(sys, "argv", ["ai", "--query", "blade"]), redirect_stdout(io.StringIO()), \
                patch.object(ai, "rpc", side_effect=[{"result": {}}, {"error": {"message": "lost"}}]) as rpc:
            with self.assertRaisesRegex(SystemExit, "lost"):
                ai.main()
            self.assertEqual(rpc.call_args_list[0].args[0], "system.version")
            rpc.assert_called_with("command.ai", {"query": "blade", "engine": "standard"}, timeout=90)

    def test_reject_unknown_groups_and_mutating_engines_before_connecting(self):
        for args in (["--group", "unknown"], ["--engine", "gemma", "--query", "blade"],
                     ["--engine", "agentic", "--execute"], ["--execute"]):
            with self.subTest(args=args), patch.object(sys, "argv", ["ai"] + args), \
                    patch.object(ai, "rpc") as rpc, redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as exit_info:
                    ai.main()
                self.assertEqual(exit_info.exception.code, 2)
                rpc.assert_not_called()

    def test_total_includes_skipped_and_does_not_claim_full_pass(self):
        out = io.StringIO()
        with patch.object(sys, "argv", ["endpoints"]), redirect_stdout(out), \
                patch.object(endpoints, "rpc", return_value={"result": {"pid": 42}}), \
                patch.multiple(endpoints, PASSED=2, FAILED=0, SKIPPED=1, TEST_GROUPS={}):
            with self.assertRaises(SystemExit) as exit_info:
                endpoints.main()
            self.assertEqual(exit_info.exception.code, 0)
        self.assertIn("2 passed, 0 failed, 1 skipped, 3 total", out.getvalue())
        self.assertNotIn("ALL TESTS PASSED", out.getvalue())
