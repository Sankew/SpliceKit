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

    def test_timed_gain_requires_explicit_support_and_confirmation(self):
        gain = 10 ** (-6 / 20)
        ready = {"capabilities": {"volumeAtPlayhead": True, "volumeKeyframeVerified": True}}
        result = {"status": "ok", "value": gain, "atPlayhead": True, "clipHandle": "obj_1", "keyframeVerified": True,
                  "playheadTime": {"seconds": 5}, "localTime": {"seconds": 2}}
        with patch.object(self.bridge, "call", side_effect=[ready, result]) as call:
            self.assertEqual(json.loads(self.server.set_inspector_property("volume", gain, True, "obj_1")), result)
            call.assert_called_with("inspector.set", property="volume", value=gain, atPlayhead=True, clipHandle="obj_1")
        for replies in ([{}], [{"capabilities": {"volumeAtPlayhead": 1, "volumeKeyframeVerified": True}}],
                        [{"capabilities": {"volumeAtPlayhead": True}}],
                        [{"capabilities": {"volumeAtPlayhead": True, "volumeKeyframeVerified": 1}}],
                        [ready, {"error": "lost"}], [ready, dict(result, keyframeVerified=1)],
                        [ready, dict(result, keyframeVerified=False)],
                        [ready, dict(result, localTime=None)], [ready, dict(result, clipHandle="obj_2")],
                        [ready, dict(result, atPlayhead=False)], [ready, dict(result, value=1)]):
            with self.subTest(replies=replies), patch.object(self.bridge, "call", side_effect=replies) as call:
                self.assertTrue(self.server.set_inspector_property("volume", gain, True, "obj_1").startswith("Error:"))
                self.assertEqual(call.call_count, len(replies))
                self.assertEqual(call.call_args_list[0].args, ("system.version",))

    def test_untimed_gain_keeps_existing_request_and_invalid_timed_writes_stop_locally(self):
        with patch.object(self.bridge, "call", return_value={"status": "ok"}) as call:
            for value in (-6, True, "0.5", float("inf")):
                self.assertIn("Error:", self.server.set_inspector_property("volume", value, True))
            self.assertIn("Error:", self.server.set_inspector_property("opacity", 0.5, True))
            self.assertIn("Error:", self.server.set_inspector_property("volume", 0.5, clip_handle="obj_1"))
            self.server.set_inspector_property("volume", 0.5)
            call.assert_called_once_with("inspector.set", property="volume", value=0.5)

    def test_legacy_ducking_is_blocked_even_with_custom_settings(self):
        from tempfile import TemporaryDirectory
        from pathlib import Path
        with TemporaryDirectory() as directory, patch.object(Path, "home", return_value=Path(directory)), \
                patch.object(self.bridge, "call", return_value={}) as call:
            path = Path(directory) / "Library/Application Support/SpliceKit/lua/examples/audio_ducking.lua"
            path.parent.mkdir(parents=True)
            path.write_text('local DUCK_AMOUNT = -9\nsk.rpc("inspector.set", {property="volume", value=pt.volume})')
            for candidate in ("examples/audio_ducking.lua", str(path)):
                self.assertIn("audio_ducking_4_1.lua", self.server.lua_execute_file(candidate))
            call.assert_not_called()
            path.write_text('require("skducking_4_1")')
            self.assertEqual(self.server.lua_execute_file(str(path)), "ok")
            call.assert_called_once_with("lua.executeFile", path=str(path))

    def test_raw_params_must_be_an_object(self):
        self.bridge.sock = self.sock
        self.assertIn("object", self.server.raw_call("test", "[]"))
        self.sock.sendall.assert_not_called()

    def test_batch_and_ai_repeats_seek_once_using_project_rate(self):
        actions = [{"type": "playback", "action": "nextFrame", "repeat": 30},
                   {"type": "playback", "action": "prevFrame10", "repeat": 100}]
        position = {"frameRate": 30000 / 1001, "seconds": 4, "duration": {"seconds": 20}}
        for ai in (False, True):
            with self.subTest(ai=ai):
                responses = ([{"actions": actions}] if ai else []) + [position, {}, position, {}]
                with patch.object(self.bridge, "call", side_effect=responses) as call:
                    if ai:
                        self.server.ai_command("move playhead")
                    else:
                        self.server.batch_timeline_actions(json.dumps(actions))
                self.assertEqual([c.args[0] for c in call.call_args_list[-4:]],
                                 ["playback.getPosition", "playback.seekToTime"] * 2)
                self.assertAlmostEqual(call.call_args_list[-3].kwargs["seconds"], 5.001)
                self.assertEqual(call.call_args_list[-1].kwargs["seconds"], 0)

    def test_failed_repeat_is_not_masked_by_later_success(self):
        with patch.object(self.bridge, "call", side_effect=[{"error": "lost reply"}, {}]) as call:
            result = self.server.batch_timeline_actions('[{"action":"blade","repeat":2}]')
        self.assertIn("FAILED: lost reply", result)
        call.assert_called_once()

    def test_beat_cuts_use_project_fps_and_respect_range_after_shift(self):
        with patch.object(self.server, "_run_structure_analyzer", return_value={"bars": [1, 2]}), \
                patch.object(self.bridge, "call", side_effect=[{"frameRate": 50}, {"applied": 1}]) as call:
            self.server.beat_sync_blade("音楽.wav", offset_frames=5, range_end=2)
        self.assertEqual(call.call_args_list[0].args, ("playback.getPosition",))
        call.assert_called_with("timeline.bladeAtTimes", times=[1.1])

    def test_audio_failures_report_helper_json_stderr_or_exit_status(self):
        for stdout, stderr, detail in [('{"error":"No audio tracks"}', "", "No audio tracks"),
                                       ("", "decoder failed", "decoder failed"), ("", "", "exit status 7")]:
            result = Mock(returncode=7, stdout=stdout, stderr=stderr)
            with self.subTest(detail=detail), patch.object(self.server, "_find_audio_analysis_tool", return_value="helper"), \
                    patch("subprocess.run", return_value=result):
                self.assertIn(detail, self.server.detect_beats("unsupported.mp4"))
                self.assertIn(detail, self.server.analyze_song_structure("unsupported.mp4"))
