"""Exercise the wire protocol with scripted sockets. No live editor required."""
import json
import unittest
from unittest.mock import Mock, patch

if __package__:
    from .mcp_support import load_server_module
else:
    from mcp_support import load_server_module


class BridgeTests(unittest.TestCase):
    def setUp(self):
        self.server = load_server_module()
        self.bridge = self.server.bridge
        self.sock = Mock()

    def test_failed_discovery_reconnects_on_first_request(self):
        self.sock.recv.return_value = b'{"id":1,"result":{"alive":true}}\n'
        with patch("socket.create_connection", side_effect=[ConnectionRefusedError(), self.sock]):
            self.assertIn("Cannot connect", self.server.bridge_status())
            self.assertIsNone(self.bridge.sock)
            self.assertTrue(json.loads(self.server.bridge_alive())["alive"])

    def test_method_parameter_and_mixed_notifications(self):
        self.bridge.sock = self.sock
        self.sock.recv.side_effect = [
            b'{"method":"event"}\n{"id":51,"result":{}}\n{"id":',
            b'1,"result":{"name":"timeline.action"}}\n{"id":2,"result":{"alive":true}}\n',
        ]
        result = self.server.bridge_describe(method="timeline.action")
        self.assertEqual(json.loads(result)["name"], "timeline.action")
        self.assertTrue(json.loads(self.server.bridge_alive())["alive"])
        sent = json.loads(self.sock.sendall.call_args_list[0].args[0])
        self.assertEqual(sent["method"], "bridge.describe")
        self.assertEqual(sent["params"], {"method": "timeline.action"})

    def test_missing_result_and_failed_status_are_not_success(self):
        self.bridge.sock = self.sock
        self.sock.recv.return_value = (
            b'{"id":1}\n{"id":2,"result":{"status":"failed","message":"Failed to open file"}}\n'
        )
        self.assertIn("error", self.bridge.call("system.version"))
        self.assertEqual(self.server.import_fcpxml("<fcpxml/>", internal=False), "Error: Failed to open file")

    def test_lost_reply_closes_connection_without_replaying_edit(self):
        self.bridge.sock = self.sock
        self.sock.recv.side_effect = [b'{"id":1', b""]
        self.assertIn("error", self.bridge.call("timeline.action", action="blade"))
        self.sock.sendall.assert_called_once()
        self.sock.close.assert_called_once()
        self.assertIsNone(self.bridge.sock)
        self.assertEqual(self.bridge._buf, b"")

    def test_raw_params_must_be_an_object(self):
        self.bridge.sock = self.sock
        self.assertIn("object", self.server.raw_call("test", "[]"))
        self.sock.sendall.assert_not_called()
