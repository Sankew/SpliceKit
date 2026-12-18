"""Exercise MCP registration and error flags with the real optional Python SDK."""
import importlib.util
import json
import unittest
from pathlib import Path
from unittest.mock import patch


class MCPProtocolTests(unittest.IsolatedAsyncioTestCase):
    async def test_tool_failures_preserve_details_and_set_is_error(self):
        try:
            from mcp.shared.memory import create_connected_server_and_client_session
        except ModuleNotFoundError as exc:
            if exc.name in ("mcp", "mcp.shared"):
                self.skipTest("Install MCP/requirements.txt for the in-memory MCP protocol test")
            raise

        path = Path(__file__).resolve().parents[1] / "MCP" / "server.py"
        spec = importlib.util.spec_from_file_location("splicekit_developer_server", path)
        server = importlib.util.module_from_spec(spec)
        with patch("socket.socket.connect", side_effect=ConnectionRefusedError) as connect:
            spec.loader.exec_module(server)
            async with create_connected_server_and_client_session(server.mcp) as session:
                tools = {t.name: t for t in (await session.list_tools()).tools}
                props = tools["set_inspector_property"].inputSchema["properties"]
                self.assertEqual(props["at_playhead"]["default"], False)
                with patch.object(server.bridge, "sock") as sock:
                    data = {"partial": False, "error": "Original curve retained."}
                    error = {"code": -32000, "message": "Gain rejected", "data": data}
                    sock.recv.side_effect = [json.dumps({"jsonrpc": "2.0", "id": 1, "error": error}).encode() + b"\n"]
                    result = await session.call_tool("set_inspector_property", {"property": "volume", "value": 0.25})
                    self.assertTrue(result.isError)
                    text = result.content[0].text
                    report, _ = json.JSONDecoder().raw_decode(text[text.index("{"):])
                    self.assertEqual(report, {"error": "Gain rejected", "code": -32000, "data": data})
                    sock.sendall.assert_called_once()
                with patch.object(server.bridge, "call", return_value={"alive": True}):
                    result = await session.call_tool("bridge_alive", {})
                    self.assertFalse(result.isError)
                    self.assertIn("alive", result.content[0].text)
                with patch.object(server.bridge, "call", return_value={"error": "Lost reply"}):
                    for name, args in (
                            ("bridge_alive", {}),
                            ("bridge_status", {}),
                            ("batch_timeline_actions", {"actions": '[{"action":"blade"}]'})):
                        result = await session.call_tool(name, args)
                        self.assertTrue(result.isError, name)
                        self.assertIn("Lost reply", result.content[0].text)
                documents = [{"summary": {"name": "A"}, "xml": "<fcpxml><project><sequence><spine/></sequence></project></fcpxml>"},
                             {"summary": {"name": "B"}, "error": "Bad source"}]
                with patch.object(server.otio_adapter, "convert", return_value=documents), \
                        patch.object(server.bridge, "call", side_effect=[
                            {"capabilities": {"fcpxmlImportAcknowledgement": True}},
                            {"status": "imported", "importOK": True, "importKind": "project"}]) as call:
                    result = await session.call_tool("import_otio", {"path": "example.edl"})
                    self.assertTrue(result.isError)
                    self.assertIn("partial", result.content[0].text)
                    self.assertIn("Bad source", result.content[0].text)
                    self.assertEqual(call.call_count, 2)
            connect.assert_not_called()
