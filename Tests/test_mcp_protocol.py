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
                params = {"property": "volume", "value": 0.25}
                for request_id, partial in enumerate((False, True), 1):
                    with self.subTest(partial=partial), patch.object(server.bridge, "sock") as sock:
                        detail = "Inspect the curve." if partial else "Original curve retained."
                        data = {"partial": partial, "error": detail}
                        error = {"code": -32000, "message": "Gain rejected", "data": data}
                        reply = {"jsonrpc": "2.0", "id": request_id, "error": error}
                        sock.recv.side_effect = [json.dumps(reply).encode() + b"\n"]
                        result = await session.call_tool("set_inspector_property", params)
                        self.assertIs(result.isError, True)
                        text = result.content[0].text
                        report, _ = json.JSONDecoder().raw_decode(text[text.index("{"):])
                        self.assertEqual(report, {"error": "Gain rejected", "code": -32000, "data": data})
                        self.assertIs(report["data"]["partial"], partial)
                        sock.sendall.assert_called_once()
                        self.assertEqual(json.loads(sock.sendall.call_args.args[0]), {
                            "jsonrpc": "2.0", "id": request_id, "method": "inspector.set", "params": params})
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
                with patch.object(server.bridge, "call") as call:
                    for tail in ('{"action":"delete","start":2,"end":4}', '{"action":"copy","action":"delete"}'):
                        result = await session.call_tool("batch_timeline_actions", {"actions": '[{"action":"blade"},' + tail + ']'})
                        self.assertIs(result.isError, True)
                    # The SDK would otherwise drop these siblings and submit a whole-selection delete.
                    for name, args in (
                            ("timeline_destructive_action", {"action": "delete", "start": 2, "end": 4}),
                            ("timeline_action", {"action": "delete", "start": 2, "dry_run": True}),
                            ("timeline_action", {"action": "delete", "dry_run": "true"}),
                            ("execute_command", {"action": "delete", "end": 4}),
                            ("execute_command", {"action": "addTransition", "freezeExtend": False}),
                            ("history_action", {"action": "undo", "dry_run": True}),
                            ("raw_call", {"method": "command.execute", "params": '{"action":"delete","start":2}'}),
                            ("raw_call", {"method": "timeline.action", "params": '{"action":"copy","\\u0061ction":"delete"}'})):
                        with self.subTest(name=name, args=args):
                            result = await session.call_tool(name, args)
                            self.assertIs(result.isError, True)
                    call.assert_not_called()
                preview = {"dry_run": True, "would_fire": True, "selector": "delete:"}
                with patch.object(server.bridge, "call", return_value=preview) as call:
                    result = await session.call_tool("execute_command", {"action": "delete", "dry_run": True})
                    self.assertFalse(result.isError)
                    call.assert_called_once_with("timeline.action", action="delete", type="timeline", dry_run=True)
                ready = {"capabilities": {"guardedTimelineActions": True, "guardedTimelineActionsV2": True}}
                trim = {"status": "partial", "freezeExtendRequested": False, "freezeExtended": False, "rippleTrimmed": True,
                        "timingChanged": True, "durationBefore": 10, "durationAfter": 9, "lastError": "Trim prompt"}
                with patch.object(server.bridge, "call", side_effect=[ready, trim]) as call:
                    result = await session.call_tool("apply_transition", {"name": "Flow", "freeze_extend": False})
                    self.assertIs(result.isError, True)
                    message = result.content[0].text
                    details, _ = json.JSONDecoder().raw_decode(message[message.index("{"):])
                    self.assertEqual({k: details[k] for k in trim}, trim)
                    self.assertEqual(call.call_count, 2)
                    self.assertIs(call.call_args.kwargs["freezeExtend"], False)
                documents = [{"summary": {"name": "A"}, "xml": "<fcpxml><project><sequence><spine/></sequence></project></fcpxml>"},
                             {"summary": {"name": "B"}, "error": "Bad source"}]
                ready = {"capabilities": {"fcpxmlImportAcknowledgement": True, "fcpxmlProjectReceiptVerified": True,
                                          "fcpxmlImportDestinationVerified": True, "fcpxmlImportDestinationCapture": True}}
                with patch.object(server.otio_adapter, "convert", return_value=documents), \
                        patch.object(server.bridge, "call", side_effect=[
                            ready, {"status": "ok", "destinationToken": "Event-A"}, ready,
                            {"status": "imported", "importOK": True, "importKind": "project", "verifiedProjectCount": 1,
                             "destinationToken": "Event-A"}]) as call:
                    result = await session.call_tool("import_otio", {"path": "example.edl"})
                    self.assertTrue(result.isError)
                    self.assertIn("partial", result.content[0].text)
                    self.assertIn("Bad source", result.content[0].text)
                    self.assertEqual(call.call_count, 4)
                    self.assertEqual(call.call_args.kwargs["expectedDestinationToken"], "Event-A")
            connect.assert_not_called()
