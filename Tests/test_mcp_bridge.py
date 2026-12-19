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
            b'{"id":true,"result":{"name":"wrong request"}}\n'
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
        # A failed handoff keeps the native message but cannot prove nothing was imported.
        result = self.server.import_fcpxml("<fcpxml><asset-clip/></fcpxml>", internal=False)
        self.assertTrue(result.startswith("Error: Unconfirmed clips import. Check Final Cut Pro before retrying"))
        self.assertIn("Failed to open file", result)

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
        ready = {"capabilities": {"volumeAtPlayhead": True, "volumeKeyframeVerified": True, "volumeCurveVerified": True}}
        result = {"status": "ok", "property": "volume", "value": gain, "atPlayhead": True,
                  "clipHandle": "obj_1", "keyframeVerified": True, "volumeCurveVerified": True,
                  "playheadTime": {"seconds": 5}, "localTime": {"seconds": 2}}
        with patch.object(self.bridge, "call", side_effect=[ready, result]) as call:
            self.assertEqual(json.loads(self.server.set_inspector_property("volume", gain, True, "obj_1")), result)
            call.assert_called_with("inspector.set", property="volume", value=gain, atPlayhead=True, clipHandle="obj_1")
        for replies in ([{}], [{"capabilities": {"volumeAtPlayhead": 1, "volumeKeyframeVerified": True}}],
                        [{"capabilities": {"volumeAtPlayhead": True}}],
                        [{"capabilities": {"volumeAtPlayhead": True, "volumeKeyframeVerified": 1}}],
                        [ready, {"error": "lost"}], [ready, None], [ready, dict(result, warning="Verify key")],
                        [ready, dict(result, property="opacity")], [ready, dict(result, keyframeVerified=1)],
                        [{"capabilities": {"volumeAtPlayhead": True, "volumeKeyframeVerified": True}}],
                        [ready, dict(result, volumeCurveVerified=1)], [ready, dict(result, partial=True)],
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
            self.assertIn("Error:", self.server.set_inspector_property("volume", 0.5, 0))
            self.assertIn("Error:", self.server.set_inspector_property("volume", 0.5, clip_handle="obj_1"))
            self.server.set_inspector_property("volume", 0.5)
            call.assert_called_once_with("inspector.set", property="volume", value=0.5)
            call.reset_mock()
            self.server.set_inspector_property("volume", 0.0)
            call.assert_called_once_with("inspector.set", property="volume", value=0.0)

    def _script_replies(self, frames):
        self.sock.recv.side_effect = [
            json.dumps({"jsonrpc": "2.0", "id": i, **frame}).encode() + b"\n"
            for i, frame in enumerate(frames, 1)
        ]
        connection = patch("socket.create_connection", side_effect=[self.sock])
        connect = connection.start()
        self.addCleanup(connection.stop)
        return connect

    def test_inspector_recovery_survives_the_rpc_boundary_without_replay(self):
        outcomes = [
            {"partial": False, "error": "Constant gain rejected. Original curve retained."},
            {"partial": True, "error": "Constant gain failed and recovery is unconfirmed. Inspect the curve."},
        ]
        connect = self._script_replies([
            {"error": {"code": -32000, "message": data["error"], "data": data}} for data in outcomes
        ])
        for i, data in enumerate(outcomes, 1):
            result = self.server.set_inspector_property("volume", 0.25)
            self.assertIsInstance(result, self.server.FailedResult)
            report = json.loads(result)
            self.assertEqual(report, {"error": data["error"], "code": -32000, "data": data})
            self.assertIs(report["data"]["partial"], data["partial"])
            self.assertEqual(self.sock.sendall.call_count, i)
            self.assertEqual(json.loads(self.sock.sendall.call_args.args[0]), {
                "jsonrpc": "2.0", "id": i, "method": "inspector.set", "params": {"property": "volume", "value": 0.25}})
        connect.assert_called_once()

    def test_inspector_ordinary_and_legacy_errors_keep_plain_messages(self):
        self._script_replies([
            {"error": {"code": -32000, "message": "No active timeline module"}},
            {"error": {"code": -32000, "message": "Rejected", "data": None}},
            {"error": "Lost reply"},
            {"result": {"error": "Invalid value"}},
        ])
        for message in ("No active timeline module", "Rejected", "Lost reply", "Invalid value"):
            self.assertEqual(self.server.set_inspector_property("volume", 0.25), f"Error: {message}")
        self.assertEqual(self.sock.sendall.call_count, 4)

    def test_unexpected_inspector_error_data_cannot_override_the_rpc_failure(self):
        details = [False, [], "unexpected", {"ok": True, "status": "ok", "error": "Inner message"}]
        self._script_replies([
            {"error": {"code": -32602, "message": "Rejected", "data": data}} for data in details
        ])
        for data in details:
            result = self.server.set_inspector_property("volume", 0.25)
            self.assertIsInstance(result, self.server.FailedResult)
            self.assertEqual(json.loads(result), {"error": "Rejected", "code": -32602, "data": data})
        self.assertEqual(self.sock.sendall.call_count, len(details))

    def test_registered_timed_inspector_raises_with_details_without_fallback(self):
        tool = next(t["func"] for t in self.server.mcp.tools if t["name"] == "set_inspector_property")
        data = {"partial": True, "error": "Inspect the curve"}
        failure = {"error": {"code": -32000, "message": "Gain rejected", "data": data}}
        ready = {"result": {"capabilities": {"volumeAtPlayhead": True, "volumeKeyframeVerified": True,
                                             "volumeCurveVerified": True}}}
        connect = self._script_replies([ready, failure])
        with self.assertRaises(self.server.BridgeError) as caught:
            tool("volume", 0.25, True, "obj_1")
        self.assertEqual(json.loads(str(caught.exception)), {"error": "Gain rejected", "code": -32000, "data": data})
        requests = [json.loads(call.args[0]) for call in self.sock.sendall.call_args_list]
        self.assertEqual([r["method"] for r in requests], ["system.version", "inspector.set"])
        self.assertEqual(requests[1]["params"], {"property": "volume", "value": 0.25, "atPlayhead": True,
                                                "clipHandle": "obj_1"})
        connect.assert_called_once()

    def test_registered_raw_inspector_call_reports_failure(self):
        tool = next(t["func"] for t in self.server.mcp.tools if t["name"] == "raw_call")
        data = {"partial": False, "error": "Original curve retained."}
        self._script_replies([{"error": {"code": -32000, "message": "Gain rejected", "data": data}}])
        with self.assertRaises(self.server.BridgeError) as caught:
            tool("inspector.set", '{"property":"volume","value":0.25}')
        self.assertEqual(json.loads(str(caught.exception)), {"error": "Gain rejected", "code": -32000, "data": data})
        self.sock.sendall.assert_called_once()

    def test_legacy_ducking_is_blocked_even_with_custom_settings(self):
        from tempfile import TemporaryDirectory
        from pathlib import Path
        with TemporaryDirectory() as directory, patch.object(Path, "home", return_value=Path(directory)), \
                patch.object(self.bridge, "call", return_value={}) as call:
            path = Path(directory) / "Library/Application Support/SpliceKit/lua/examples/audio_ducking.lua"
            path.parent.mkdir(parents=True)
            helper = path.parents[1] / "lib/skutil.lua"
            helper.parent.mkdir()
            bundled = (Path(__file__).resolve().parents[1] / "Lua Scripts/lib/skutil.lua").read_text()
            for setting, library in ((-15.0, "return {}"), (-15.0, bundled), (-9.0, "-- personal helper\nreturn {}")):
                helper.write_text(library)
                legacy = (f"local DUCK_AMOUNT = {setting}\nlocal NORMAL_VOLUME = 0.0\n"
                          'sk.seek(pt.time)\nsk.timeline("addKeyframe")\n'
                          'sk.rpc("inspector.set", {property = "volume", value = pt.volume})\n')
                path.write_text(legacy)
                for candidate in ("examples/audio_ducking.lua", str(path)):
                    self.assertIn("audio_ducking_4_1.lua", self.server.lua_execute_file(candidate))
                self.assertEqual(path.read_text(), legacy)
                self.assertEqual(helper.read_text(), library)
                call.assert_not_called()
            path.write_text('require("skducking_4_1")')
            self.assertEqual(self.server.lua_execute_file(str(path)), "ok")
            call.assert_called_once_with("lua.executeFile", path=str(path))

    def test_mixer_distinguishes_unavailable_gain_and_incomplete_writes(self):
        fader = {"index": 0, "lane": 1, "volumeAvailable": False, "volumeDB": 0}
        gain = {"ok": True, "handle": "h", "volumeLinear": 0.501187, "volumeDB": -6}
        batch = {"ok": True, "results": [gain]}
        with patch.object(self.bridge, "call", side_effect=[
                {"faders": [fader]}, gain, batch, dict(gain, partial=True), dict(batch, warning="unconfirmed")]) as call:
            self.assertIn("gain unavailable", self.server.mixer_get_state())
            self.assertIn("-6.0 dB", self.server.mixer_set_volume("h", -6))
            request = [{"handle": "h", "volumeDB": -6}]
            self.assertIn("-6.0 dB", self.server.mixer_set_all_volumes(request))
            self.assertIsInstance(self.server.mixer_set_volume("h", -6), self.server.FailedResult)
            self.assertIsInstance(self.server.mixer_set_all_volumes(request), self.server.FailedResult)
            self.assertEqual(call.call_count, 5)

    def test_mixer_rollback_diagnostics_survive_the_rpc_boundary(self):
        self.bridge.sock = self.sock
        data = {"status": "partial", "partial": True, "failedIndex": 1,
                "completedIndices": [], "skippedIndices": [2],
                "results": [{"ok": False, "status": "restored"},
                            {"ok": False, "status": "unconfirmed", "error": "restore failed"},
                            {"ok": False, "status": "skipped"}]}
        error = {"code": -32000, "message": "Rollback failed", "data": data}
        replies = [{"id": i, "error": error} for i in (1, 2)]
        replies.append({"id": 3, "error": {"code": -32000, "message": "Handle not found"}})
        self.sock.recv.return_value = b"".join(json.dumps(r).encode() + b"\n" for r in replies)
        for result in (self.server.mixer_set_volume("h", -6),
                       self.server.mixer_set_all_volumes([{"handle": "h", "volumeDB": -6}])):
            self.assertIsInstance(result, self.server.FailedResult)
            self.assertEqual(json.loads(result)["data"], data)
            self.assertIn("Rollback failed", result)
        self.assertEqual(self.server.mixer_set_volume("h", -6), "Error: Handle not found")
        self.assertEqual(self.sock.sendall.call_count, 3)

    def test_raw_params_must_be_an_object(self):
        self.bridge.sock = self.sock
        self.assertIn("object", self.server.raw_call("test", "[]"))
        self.sock.sendall.assert_not_called()

    def test_transcript_read_revision_and_guarded_edit_receipts(self):
        ready = {"capabilities": {"transcriptRevision": True}}
        operations = [
            ("deleteWords", self.server.delete_transcript_words, (1, 2), {"deletedWords": 2}),
            ("moveWords", self.server.move_transcript_words, (1, 2, 4), {"movedWords": 2}),
            ("setSpeaker", self.server.set_transcript_speaker, (1, 2, "A"), {"startIndex": 1, "count": 2, "speaker": "A"}),
            ("deleteSilences", self.server.delete_transcript_silences, (), {"deletedCount": 0, "totalSilences": 0}),
        ]
        frames = [{"result": {"revision": "r1"}}, {"result": {"revision": "r2"}}]
        for _, _, _, receipt in operations:
            frames.extend([{"result": ready}, {"result": dict(receipt, status="ok")},
                           {"result": ready}, {"error": {"message": "stale transcript"}}])
        self._script_replies(frames)
        self.assertIn("Revision: r1", self.server.get_transcript())
        self.assertIn("Revision: r2", self.server.search_transcript("word"))
        for method, tool, args, receipt in operations:
            self.assertEqual(json.loads(tool(*args, expected_revision="r2")), dict(receipt, status="ok"))
            stale = tool(*args, expected_revision="r1")
            self.assertIsInstance(stale, self.server.FailedResult)
            self.assertIn("stale transcript", stale)
            requests = [json.loads(c.args[0]) for c in self.sock.sendall.call_args_list[-4:]]
            self.assertEqual([r["method"] for r in requests], ["system.version", "transcript." + method] * 2)
            self.assertEqual([r["params"]["expectedRevision"] for r in requests[1::2]], ["r2", "r1"])
        self.assertEqual(self.sock.sendall.call_count, len(frames))

    def test_transcript_incomplete_receipts_do_not_hide_prior_splits(self):
        tool = self.server.delete_transcript_silences
        with patch.object(self.bridge, "call", return_value={"capabilities": {"transcriptRevision": 1}}) as call:
            self.assertIn("expected_revision", tool(expected_revision=" "))
            self.assertIsInstance(tool(expected_revision="r1"), self.server.FailedResult)
            call.assert_called_once_with("system.version")
        for reply in ({"status": "partial", "lastError": "selection failed", "splits": 2, "deletedCount": 0},
                      {"status": "ok", "totalSilences": 2, "deletedCount": 0},
                      {"status": "ok", "totalSilences": 1, "deletedCount": True},
                      {"status": "ok", "uncertain": True, "totalSilences": 0, "deletedCount": 0}):
            with patch.object(self.bridge, "guarded_call", return_value=reply) as call:
                result = tool(expected_revision="r1")
                self.assertIsInstance(result, self.server.FailedResult)
                self.assertEqual({k: json.loads(result)[k] for k in reply}, reply)
                call.assert_called_once()

    timeline_ready = {"capabilities": {"guardedTimelineActions": True, "guardedTimelineActionsV2": True}}

    @staticmethod
    def guarded_result(*counts):
        n = len(counts)
        return {"status": "ok", "guarded": True, "count": n, "executed": n, "results": ["OK"] * n,
                "completedIndices": list(range(n)), "skippedIndices": [],
                "receipts": [{"index": i, "attempted": c, "completed": c, "confirmed": True, "uncertain": False}
                             for i, c in enumerate(counts)]}

    def test_batch_and_standard_ai_submit_repeated_frame_steps_once(self):
        actions = [{"type": "playback", "action": "nextFrame", "repeat": 30},
                   {"type": "playback", "action": "prevFrame10", "repeat": 100}]
        ready = self.timeline_ready
        plan = {"actions": actions, "seekTimebase": "project", "planToken": "bound"}
        success = self.guarded_result(30, 100)
        self._script_replies([{"result": r} for r in (ready, success, ready, plan, ready, success)])
        self.assertIn("Executed 2 actions", self.server.batch_timeline_actions(json.dumps(actions)))
        self.assertIn("AI executed 2 actions", self.server.ai_command("move playhead"))
        requests = [json.loads(c.args[0]) for c in self.sock.sendall.call_args_list]
        self.assertEqual([r["method"] for r in requests], ["system.version", "timeline.batchActions",
                         "system.version", "command.ai", "system.version", "timeline.batchActions"])
        self.assertEqual(requests[1]["params"], {"actions": actions})
        self.assertEqual(requests[3]["params"]["engine"], "standard")
        self.assertEqual(requests[5]["params"], {"actions": actions, "expectedPlanToken": "bound"})

    def test_single_selection_requires_native_verification_and_allows_aliases(self):
        seek = {"status": "ok", "seconds": 2.003, "actualTime": 2, "verified": True, "time": {"seconds": 2}}
        select = {"status": "ok", "action": "selectClipAtPlayhead:"}
        with patch.object(self.bridge, "call", side_effect=[seek, self.timeline_ready, select,
                                                          self.timeline_ready, dict(select, verified=True)]) as call:
            self.assertEqual(json.loads(self.server.seek_to_time(2.003)), seek)
            self.assertIsInstance(self.server.timeline_action("selectClipAtPlayhead"), self.server.FailedResult)
            self.assertIs(json.loads(self.server.timeline_navigation_action("selectClipAtPlayhead"))["verified"], True)
            self.assertEqual(call.call_count, 5)

    def test_command_and_raw_aliases_cannot_treat_generic_ok_as_verified(self):
        with patch.object(self.bridge, "call", side_effect=[self.timeline_ready, {"status": "ok"}] * 3) as call:
            for result in (self.server.execute_command("selectClipAtPlayhead"),
                           self.server.raw_call("command.execute", '{"action":"selectClipAtPlayhead"}'),
                           self.server.raw_call("timeline.batchActions", '{"actions":[{"action":"delete"}]}')):
                self.assertIsInstance(result, self.server.FailedResult)
            self.assertEqual([c.args[0] for c in call.call_args_list[1::2]],
                             ["timeline.action", "timeline.action", "timeline.batchActions"])
        with patch.object(self.bridge, "call", return_value={"capabilities": {"volumeAtPlayhead": True}}) as call:
            self.assertIsInstance(self.server.raw_call("inspector.set", '{"property":"volume","value":1,"atPlayhead":true}'),
                                  self.server.FailedResult)
            call.assert_called_once_with("system.version")

    def test_failed_repeat_preserves_progress_even_in_first_entry(self):
        failure = dict(self.guarded_result(2), status="partial", executed=0, failedIndex=0, failedRepetition=1,
                       lastError="lost reply", completedIndices=[], skippedIndices=[1])
        failure["receipts"][0].update(completed=1, confirmed=False, uncertain=True)
        with patch.object(self.bridge, "call", side_effect=[self.timeline_ready, failure]) as call:
            result = self.server.batch_timeline_actions('[{"action":"blade","repeat":2},{"action":"delete"}]')
            self.assertIsInstance(result, self.server.FailedResult)
            report = json.loads(result)
            self.assertEqual(report["receipts"], failure["receipts"])
            self.assertEqual(report["failedRepetition"], 1)
            self.assertEqual(report["skippedIndices"], [1])
            self.assertEqual(call.call_count, 2)

    def test_invalid_tail_is_rejected_before_first_edit(self):
        for tail in (None, {"type": "wait", "seconds": -1}, {"type": "wait", "repeat": "oops"},
                     {"type": "unknown"}, {"action": "cut", "repeat": True}):
            with patch.object(self.bridge, "call") as call:
                self.assertIn("Error:", self.server.batch_timeline_actions(json.dumps([{"action": "blade"}, tail])))
                call.assert_not_called()

    def test_batch_json_rejects_ranged_deletes_and_duplicate_or_conflicting_members_before_dispatch(self):
        invalid = [
            '{"type":"timeline","action":"delete","start":2,"end":4}',
            '{"action":"delete","freezeExtend":false}',
            '{"type":"playback","action":"nextFrame","seconds":3}',
            '{"type":"wait","seconds":1,"action":"delete"}',
            '{"type":"seek","seconds":1,"offset":2}',
            '{"type":"effect","name":"Blur","effectID":"other"}',
            '{"type":"effect","name":"Blur","freezeExtend":true}',
            '{"type":"transition","name":"Flow","freezeExtend":false,"freezeExtend":true}',
            '{"type":"repeat_pattern","repeat":1,"actions":[{"action":"delete"}]}',
            '{"type":"repeat_pattern","count":1,"actions":[{"action":"delete","end":4}]}',
            '{"type":"repeat_pattern","actions":[{"action":"delete","repeat":1,"repeat":2}]}',
            '{"action":"copy","action":"delete"}',
            r'{"action":"copy","\u0061ction":"delete"}',
        ]
        with patch.object(self.bridge, "call") as call:
            for tail in invalid:
                with self.subTest(tail=tail):
                    source = '[{"action":"blade"},' + tail + ']'
                    self.assertTrue(self.server.batch_timeline_actions(source).startswith("Error:"))
                    raw = self.server.raw_call("timeline.batchActions", '{"actions":' + source + '}')
                    self.assertTrue(raw.startswith(("Error:", "Invalid JSON params:")))
            for params in ('{"actions":[],"actions":[{"action":"delete"}]}',
                           '{"actions":[{"action":"delete"}],"start":2}'):
                self.assertTrue(self.server.raw_call("timeline.batchActions", params).startswith(("Error:", "Invalid JSON params:")))
            self.assertIn("Error:", self.server.batch_apply_effect(name="Blur", effectID="other"))
            call.assert_not_called()
        select = {"type": "timeline", "action": "selectClipAtPlayhead", "repeat": 1}
        delete = {"type": "timeline", "action": "delete", "repeat": 1}
        effect = {"type": "effect", "effectID": 'id:"quoted"\\:end'}
        for steps, expected in (([{"action": "selectClipAtPlayhead"}, {"action": "delete"}], [select, delete]),
                                ([{"type": "repeat_pattern", "count": 2, "actions": [effect]}], [effect, effect])):
            with patch.object(self.bridge, "call", side_effect=[self.timeline_ready, self.guarded_result(1, 1)]) as call:
                self.assertIn("Executed 2 actions", self.server.batch_timeline_actions(json.dumps(steps)))
                call.assert_called_with("timeline.batchActions", actions=expected)
                self.assertEqual(call.call_count, 2)

    def test_command_aliases_check_every_field_before_dispatch_and_keep_previews(self):
        invalid = [
            '{"type":"timeline","action":"delete","start":2,"end":4}',
            '{"action":"delete","start":2,"end":4,"dry_run":true}',
            '{"action":"delete","dry_run":"true"}',
            '{"action":"delete","repeat":2}',
            '{"action":"delete","repeat":true}',
            '{"action":"delete","freezeExtend":false}',
            '{"action":"addTransition","freezeExtend":0}',
            '{"action":"delete","type":"timeline","target":"obj_1"}',
            '{"action":"copy","action":"delete"}',
            r'{"action":"copy","\u0061ction":"delete"}',
            '{"action":"delete","dry_run":true,"dry_run":false}',
            '{"type":"playback","action":"playPause","dry_run":true}',
            '{"type":"playback","action":"playPause","start":2}',
            '{"action":" "}',
            '{"action":"selectClipAtPlayhead","start":2}',
            '{"action":"selectClipAtPlayhead","dry_run":true,"target":"obj_1"}',
            '{"action":"addTransition","freezeExtend":false,"start":1}',
            '{"action":"addTransitionToAll","freeze_extend":false}',
        ]
        with patch.object(self.bridge, "call") as call:
            for params in invalid:
                for method in ("command.execute", "timeline.action"):
                    with self.subTest(method=method, params=params):
                        result = self.server.raw_call(method, params)
                        self.assertTrue(result.startswith(("Error:", "Invalid JSON params:")))
            for tool, kwargs in ((self.server.execute_command, {"action": "playPause", "type": "playback", "dry_run": True}),
                                 (self.server.execute_command, {"action": "delete", "freeze_extend": False}),
                                 (self.server.timeline_action, {"action": "blade", "freeze_extend": True}),
                                 (self.server.timeline_action, {"action": "delete", "dry_run": 1})):
                with self.subTest(tool=tool.__name__, kwargs=kwargs):
                    self.assertTrue(tool(**kwargs).startswith("Error:"))
            call.assert_not_called()

        preview = {"dry_run": True, "would_fire": False, "selector": "delete:", "note": "No action was performed."}
        edit = {"status": "ok", "action": "delete:"}
        queued = {"status": "dispatched", "correlation_id": "c-1", "method": "timeline.action"}
        replies = [preview, preview, preview, dict(preview, would_fire="yes"), edit, queued,
                   dict(queued, correlation_id=""), edit, {"status": "ok", "type": "playback"}, queued]
        with patch.object(self.bridge, "call", side_effect=replies) as call:
            for result in (self.server.raw_call("command.execute", '{"action":"delete","dry_run":true}'),
                           self.server.execute_command("delete", dry_run=True),
                           self.server.timeline_destructive_action("delete", dry_run=True)):
                self.assertEqual(json.loads(result), preview)
            # A malformed preview or an ordinary edit reply is never a preview.
            self.assertIsInstance(self.server.raw_call("timeline.action", '{"action":"delete","dry_run":true}'),
                                  self.server.FailedResult)
            self.assertIsInstance(self.server.timeline_action("delete", dry_run=True), self.server.FailedResult)
            # An asynchronous acknowledgement is only a submission receipt.
            self.assertEqual(json.loads(self.server.raw_call("command.execute", '{"action":"blade","async":true}')), queued)
            self.assertIsInstance(self.server.raw_call("timeline.action", '{"action":"blade","async":true}'),
                                  self.server.FailedResult)
            # The plain whole-selection delete and an ordinary palette command still work.
            self.assertEqual(json.loads(self.server.execute_command("delete")), edit)
            self.assertEqual(json.loads(self.server.execute_command("playPause", type="playback"))["type"], "playback")
            self.assertIsInstance(self.server.timeline_action("delete"), self.server.FailedResult)
        self.assertEqual([(c.args[0], c.kwargs) for c in call.call_args_list], [
            ("timeline.action", {"action": "delete", "dry_run": True}),
            ("timeline.action", {"action": "delete", "type": "timeline", "dry_run": True}),
            ("timeline.action", {"action": "delete", "dry_run": True}),
            ("timeline.action", {"action": "delete", "dry_run": True}),
            ("timeline.action", {"action": "delete", "dry_run": True}),
            ("timeline.action", {"action": "blade", "async": True}),
            ("timeline.action", {"action": "blade", "async": True}),
            ("timeline.action", {"action": "delete", "type": "timeline"}),
            ("command.execute", {"action": "playPause", "type": "playback"}),
            ("timeline.action", {"action": "delete", "dry_run": False}),
        ])
        # Former raw shortcuts dropped dry_run for selection and re-sent transitions.
        with patch.object(self.bridge, "call", side_effect=[preview, preview, preview]) as call:
            for params in ('{"action":"selectClipAtPlayhead","dry_run":true}',
                           '{"type":"timeline","action":"addTransition","dry_run":true,"freezeExtend":false}',
                           '{"action":"addTransitionToAll","dry_run":true,"freezeExtend":false}'):
                self.assertEqual(json.loads(self.server.raw_call("command.execute", params)), preview)
        self.assertEqual([(c.args[0], c.kwargs) for c in call.call_args_list], [
            ("timeline.action", {"action": "selectClipAtPlayhead", "dry_run": True}),
            ("timeline.action", {"type": "timeline", "action": "addTransition", "dry_run": True, "freezeExtend": False}),
            ("timeline.action", {"action": "addTransitionToAll", "dry_run": True, "freezeExtend": False}),
        ])

    def test_default_transitions_keep_explicit_false_through_every_client_route(self):
        good = {"status": "ok", "freezeExtendRequested": False, "freezeExtended": False, "rippleTrimmed": False,
                "timingChanged": False, "durationBefore": 10, "durationAfter": 10}
        extended = dict(good, freezeExtendRequested=True)
        routes = [
            (lambda: self.server.execute_command("addTransition", freeze_extend=False), good, False),
            (lambda: self.server.timeline_action("addTransitionToAll", freeze_extend=False), good, False),
            (lambda: self.server.raw_call("command.execute", '{"action":"addTransitionToAll","freezeExtend":false}'), good, False),
            (lambda: self.server.raw_call("timeline.action", '{"action":"addTransition","freezeExtend":false}'), extended, None),
            (lambda: self.server.execute_command("addTransition", freeze_extend=True), extended, True),
        ]
        for route, receipt, expected in routes:
            with patch.object(self.bridge, "call", side_effect=[self.timeline_ready, receipt]) as call:
                result = route()
                if expected is None:
                    self.assertIsInstance(result, self.server.FailedResult)
                else:
                    self.assertEqual(json.loads(result), receipt)
                self.assertEqual(call.call_args_list[0].args, ("system.version",))
                self.assertEqual(call.call_args.args, ("timeline.action",))
                self.assertIs(call.call_args.kwargs["freezeExtend"], expected is not False and expected is not None)
        steps = [{"action": "addTransition", "freezeExtend": False}, {"action": "addTransitionToAll", "freezeExtend": False}]
        for fields in (good, extended):
            result = self.guarded_result(1, 1)
            for receipt in result["receipts"]:
                receipt.update(fields)
            with patch.object(self.bridge, "call", side_effect=[self.timeline_ready, result]) as call:
                report = self.server.batch_timeline_actions(json.dumps(steps))
                self.assertEqual(isinstance(report, self.server.FailedResult), fields is extended)
                call.assert_called_with("timeline.batchActions", actions=[{"type": "timeline", **s, "repeat": 1}
                                                                          for s in steps])
                self.assertEqual(call.call_count, 2)

    def test_unconfirmed_prerequisite_never_dispatches_independent_delete(self):
        plan = '[{"action":"selectClipAtPlayhead"},{"action":"delete"}]'
        good = self.guarded_result(1, 1)
        for reply in ({}, {"error": "connection closed"}, dict(good, status="cancelled"),
                      dict(good, ok=False), dict(good, guarded=1), dict(good, completedIndices=[1, 1]),
                      dict(good, receipts=[]), dict(good, receipts=[dict(good["receipts"][0], confirmed=False),
                                                                  good["receipts"][1]])):
            with patch.object(self.bridge, "call", side_effect=[self.timeline_ready, reply]) as call:
                self.assertIsInstance(self.server.batch_timeline_actions(plan), self.server.FailedResult)
                self.assertEqual([c.args[0] for c in call.call_args_list], ["system.version", "timeline.batchActions"])
        with patch.object(self.bridge, "call", return_value={"capabilities": {"guardedTimelineActions": 1}}) as call:
            self.assertIsInstance(self.server.batch_timeline_actions(plan), self.server.FailedResult)
            call.assert_called_once_with("system.version")

    def test_ai_effect_pattern_rejects_changed_or_consumed_target_and_keeps_gemma_separate(self):
        effect = {"type": "effect", "name": "Blur"}
        plan = {"actions": [{"type": "repeat_pattern", "count": 2, "actions": [effect]}], "seekTimebase": "project", "planToken": "once"}
        for reply in ({"error": "selection ignored"}, {"error": "project changed"}, {"error": "token consumed"}):
            with patch.object(self.bridge, "guarded_call", side_effect=[plan, reply]) as call:
                self.assertIsInstance(self.server.ai_command("blur"), self.server.FailedResult)
                self.assertEqual(call.call_count, 2)
                self.assertEqual(call.call_args.kwargs, {"actions": [effect, effect], "expectedPlanToken": "once"})
        with patch.object(self.bridge, "guarded_call", return_value={"actions": [effect]}) as call:
            self.assertIn("Error:", self.server.ai_command("blur"))
            call.assert_called_once()
        with patch.object(self.bridge, "call", side_effect=[self.timeline_ready, {"summary": "done"},
                                                            self.timeline_ready, {"status": "partial", "steps": [1]}]) as call:
            self.assertEqual(self.server.ai_command_gemma("blur", "model"), "done")
            self.assertIsInstance(self.server.ai_command_gemma("blur", "model"), self.server.FailedResult)
            self.assertEqual([c.args[0] for c in call.call_args_list], ["system.version", "command.aiGemma"] * 2)

    def test_ai_project_seek_and_navigation_require_current_guard_and_a_complete_plan(self):
        actions = [{"type": "seek", "seconds": 3}, {"type": "timeline", "action": "blade", "repeat": 1}]
        old = {"capabilities": {"guardedTimelineActions": True}}
        with patch.object(self.bridge, "call", return_value=old) as call:
            for result in (self.server.ai_command("remove first 2s"), self.server.ai_command_gemma("cut"),
                           self.server.batch_timeline_actions('[{"type":"seek","seconds":2},{"action":"delete"}]'),
                           self.server.apply_transition("Flow")):
                self.assertIsInstance(result, self.server.FailedResult)
            self.assertEqual([c.args[0] for c in call.call_args_list], ["system.version"] * 4)
        plan = {"actions": actions, "planToken": "one"}
        for bad in (plan, dict(plan, seekTimebase="absolute"), dict(plan, seekTimebase="project",
                    actions=[{"type": "unknown"}, {"action": "delete"}]), {"error": "ambiguous removal"}):
            with patch.object(self.bridge, "call", side_effect=[self.timeline_ready, bad]) as call:
                result = self.server.ai_command("remove first 2s")
                self.assertTrue(isinstance(result, self.server.FailedResult) or result.startswith("Error:"))
                self.assertEqual(call.call_count, 2)
        with patch.object(self.bridge, "call", side_effect=[self.timeline_ready, dict(plan, seekTimebase="project"),
                                                          self.timeline_ready, self.guarded_result(1, 1)]) as call:
            self.assertIn("AI executed 2", self.server.ai_command("cut at 3s"))
            call.assert_called_with("timeline.batchActions", actions=actions, expectedPlanToken="one")

    def test_transitions_preserve_explicit_false_and_fail_on_pending_or_observed_trim(self):
        good = {"status": "ok", "freezeExtendRequested": False, "freezeExtended": False, "rippleTrimmed": False,
                "timingChanged": False, "durationBefore": 10, "durationAfter": 10}
        trim = dict(good, status="partial", timingChanged=True, rippleTrimmed=True, durationAfter=9, lastError="Trim")
        frames = [dict(good, freezeExtendRequested=True), good, dict(good, freezeExtendRequested=True),
                  trim, dict(good, promptObserved=True), good]
        self._script_replies([{"result": r} for frame in frames for r in (self.timeline_ready, frame)])
        for kwargs, frame in zip(({}, {"freeze_extend": False}, {"freeze_extend": True}), frames):
            self.assertEqual(json.loads(self.server.apply_transition("Flow", **kwargs)), frame)
        for frame in frames[3:5]:
            result = self.server.apply_transition("Flow", freeze_extend=False)
            self.assertIsInstance(result, self.server.FailedResult)
            self.assertEqual({k: json.loads(result)[k] for k in frame}, frame)
        self.assertEqual(json.loads(self.server.apply_transition_to_all_clips()), good)
        requests = [json.loads(c.args[0]) for c in self.sock.sendall.call_args_list]
        self.assertEqual(len(requests), 12)
        for request, expected in zip(requests[1::2], (True, False, True, False, False, False)):
            self.assertIs(request["params"]["freezeExtend"], expected)
        step = {"type": "transition", "name": "Flow", "freezeExtend": False}
        for fields in (good, trim):
            result = self.guarded_result(1)
            result["receipts"][0].update(fields)
            with patch.object(self.bridge, "call", side_effect=[self.timeline_ready, result]) as call:
                report = self.server.batch_timeline_actions(json.dumps([step]))
                self.assertEqual(isinstance(report, self.server.FailedResult), fields == trim)
                self.assertEqual(json.loads(report)["receipts"], result["receipts"])
                call.assert_called_with("timeline.batchActions", actions=[step])
                self.assertEqual(call.call_count, 2)

    def test_consumed_plan_token_is_never_replayed_after_refusal(self):
        ready = {"result": self.timeline_ready}
        plan = {"result": {"actions": [{"type": "effect", "name": "Blur"}], "seekTimebase": "project", "planToken": "once"}}
        self._script_replies([ready, plan, ready, {"result": self.guarded_result(1)},
                              ready, plan, ready, {"error": {"message": "token consumed"}}])
        self.assertIn("AI executed 1", self.server.ai_command("blur"))
        refused = self.server.ai_command("blur again")
        self.assertIsInstance(refused, self.server.FailedResult)
        self.assertIn("token consumed", refused)
        requests = [json.loads(c.args[0]) for c in self.sock.sendall.call_args_list]
        self.assertEqual([r["method"] for r in requests],
                         ["system.version", "command.ai", "system.version", "timeline.batchActions"] * 2)
        self.assertEqual([r["params"]["expectedPlanToken"] for r in requests[3::4]], ["once", "once"])

    def test_batch_diagnostics_include_unconfirmed_names_failed_cuts_and_partial_queue(self):
        warning = {"status": "partial", "applied": 1, "count": 1, "failedIndex": 0, "completedIndices": [],
                   "skippedIndices": [], "markers": [{"success": True, "warning": "name unverified", "time": 1}]}
        cases = [(self.server.add_markers_at_times, '[{"time":1,"name":"A"}]', warning),
                 (self.server.import_srt_as_markers, "1\n00:00:01,000 --> 00:00:02,000\nA", warning),
                 (self.server.blade_at_times, "[1]", {"status": "ok", "applied": 0, "count": 1,
                                                      "cuts": [{"success": False, "error": "no blade"}]}),
                 (self.server.batch_export, "all", {"status": "partial", "total": 2, "exported": 1,
                                                    "clips": [{"status": "queued"}, {"error": "bad range"}]}),
                 (self.server.mixer_set_all_volumes, [{"handle": "h", "volumeDB": -6}],
                  {"ok": True, "results": [{"error": "missing handle"}]})]
        for method, arg, reply in cases:
            with self.subTest(method=method.__name__), patch.object(
                    self.bridge, "guarded_call" if method in (self.server.add_markers_at_times,
                    self.server.import_srt_as_markers, self.server.blade_at_times) else "call", return_value=reply) as call:
                report = method(arg)
                self.assertIsInstance(report, self.server.FailedResult)
                details = json.loads(report)
                if method == self.server.batch_export:
                    self.assertIn("submitted and unconfirmed", details.pop("submission"))
                self.assertEqual(details, reply)
                call.assert_called_once()
        queued = {"status": "queued", "total": 1, "exported": 1, "completedIndices": [0], "skippedIndices": [],
                  "queueConfirmed": True, "clips": [{"status": "queued", "success": True, "queueConfirmed": True}]}
        with patch.object(self.bridge, "call", return_value=queued):
            report = self.server.batch_export()
            self.assertNotIsInstance(report, self.server.FailedResult)
            self.assertEqual(json.loads(report)["status"], "queued")

    def test_first_split_and_share_attempts_are_never_reported_as_skipped_or_replayed(self):
        for share in (False, True):
            change = {"index": 0, "stage": "queue" if share else "blade", "files": ["A.mov"] if share else []}
            pending = {"status": "partial", "completedIndices": [], "skippedIndices": [1], "failedIndex": 0,
                       "attemptedIndices": [0], "uncertainIndices": [0], "uncertain": True,
                       "attemptedChange": change, "lastError": "inspection required"}
            entry = {"index": 0, "success": False, "attempted": True, "uncertain": True, "attemptedChange": change}
            pending.update({"total": 2, "exported": 0, "clips": [dict(entry, queueConfirmed=False)]} if share else
                           {"count": 2, "applied": 0, "cuts": [entry]})
            with patch.object(self.bridge, "call", side_effect=[pending] if share else [self.timeline_ready, pending]) as call:
                result = self.server.batch_export() if share else self.server.blade_at_times("[1, 2]")
                self.assertIsInstance(result, self.server.FailedResult)
                self.assertEqual(json.loads(result), pending)
                self.assertEqual(call.call_count, 1 if share else 2)
        split = {"status": "partial", "count": 3, "applied": 1, "completedIndices": [0], "attemptedIndices": [0, 1],
                 "uncertainIndices": [1], "skippedIndices": [2], "failedIndex": 1, "uncertain": True,
                 "verifiedChanges": [{"stage": "blade", "timelineTime": 3601}],
                 "attemptedChange": {"stage": "blade", "timelineTime": 3602}, "lastError": "unconfirmed split"}
        with patch.object(self.bridge, "call", side_effect=[self.timeline_ready, split]) as call:
            result = self.server.blade_at_times("[1, 2, 3]")
            self.assertIsInstance(result, self.server.FailedResult)
            self.assertEqual(json.loads(result), split)
            self.assertEqual(call.call_count, 2)
        old = {"status": "partial", "attemptedIndex": 0, "attemptedFiles": ["A.mov"], "uncertain": True,
               "completedIndices": [], "skippedIndices": [0, 1], "exported": 0, "total": 2}
        with patch.object(self.bridge, "call", return_value=old) as call:
            result = json.loads(self.server.batch_export())
            self.assertEqual((result["attemptedIndices"], result["uncertainIndices"], result["skippedIndices"]), ([0], [0], [1]))
            self.assertEqual(result["attemptedFiles"], ["A.mov"])
            call.assert_called_once()
        late = dict(pending, exported=1, queueConfirmed=False,
                    clips=[dict(entry, success=True, status="queued", warning="late", queueConfirmed=False)])
        with patch.object(self.bridge, "call", return_value=late) as call:
            report = self.server.batch_export()
            self.assertIsInstance(report, self.server.FailedResult)
            self.assertIn("submitted and unconfirmed", report)
            self.assertEqual(json.loads(report)["attemptedChange"], change)
            call.assert_called_once()
        good = {"status": "ok", "count": 2, "applied": 2, "completedIndices": [1, 0], "skippedIndices": [],
                "attemptedIndices": [1, 0], "uncertainIndices": [],
                "cuts": [{"success": True, "timelineTime": 3601}, {"success": True, "timelineTime": 3602}]}
        for reply in (good, dict(good, uncertainIndices=[1]), dict(good, attemptedIndices=[1, 1])):
            with patch.object(self.bridge, "call", side_effect=[self.timeline_ready, reply]) as call:
                result = self.server.blade_at_times("[2, 1]")
                self.assertEqual(isinstance(result, self.server.FailedResult), reply != good)
                self.assertEqual(call.call_count, 2)

    def test_old_and_void_share_submissions_are_unconfirmed_without_retry(self):
        for flag in (False, None):
            reply = {"status": "queued", "total": 1, "exported": 1, "clips": [{"status": "queued", "success": True}],
                     "completedIndices": [0], "skippedIndices": []}
            if flag is not None:
                reply["queueConfirmed"] = flag
            with patch.object(self.bridge, "call", return_value=reply) as call:
                report = self.server.batch_export()
                self.assertIsInstance(report, self.server.FailedResult)
                self.assertIn("submitted and unconfirmed", report)
                call.assert_called_once()

    def test_trimmed_scene_times_and_verified_mixed_scale_range(self):
        # Source starts at 10s. The clip starts at 1h + one 24fps frame.
        start, duration = 3600 + 1 / 24, 1001 / 30000
        scene = {"time": 10.5, "timelineTime": start + 0.5}
        reply = {"status": "ok", "sceneChanges": [scene], "count": 1, "applied": 1,
                 "detectedCount": 3, "excludedCount": 2}
        with patch.object(self.bridge, "call", return_value=reply) as call:
            self.assertEqual(json.loads(self.server.blade_scene_changes()), reply)
            call.assert_called_once_with("scene.detect", threshold=0.35, action="blade", sampleInterval=0.1)
        with patch.object(self.bridge, "call", return_value=dict(reply, sceneChanges=[{"time": 10.5}])):
            self.assertIn("Error:", self.server.mark_scene_changes())
        with patch.object(self.bridge, "call", return_value=dict(reply, excludedCount=1)):
            self.assertIn("Error:", self.server.mark_scene_changes())
        verified = {"status": "ok", "rangeStartSet": True, "rangeEndSet": True, "startSeconds": start,
                    "endSeconds": start + duration, "verified": True}
        with patch.object(self.bridge, "call", side_effect=[verified, dict(verified, verified=1)]):
            self.assertEqual(json.loads(self.server.set_timeline_range(start, start + duration)), verified)
            self.assertIsInstance(self.server.set_timeline_range(start, start + duration), self.server.FailedResult)

    def test_guarded_clip_traversal_and_relative_edits(self):
        failure = {"status": "partial", "failedIndex": 1, "lastError": "selection ignored", "completedIndices": [0]}
        for tool, kwargs, action in ((self.server.batch_apply_effect, {"effectID": "blur"}, {"type": "effect", "effectID": "blur"}),
                                     (self.server.batch_color_correct, {}, {"type": "timeline", "action": "addColorBoard"})):
            with patch.object(self.bridge, "guarded_call", side_effect=[failure, self.guarded_result(1, 1)]) as call:
                report = tool(**kwargs, clip_count=3)
                self.assertIsInstance(report, self.server.FailedResult)
                self.assertEqual(json.loads(report)["completedIndices"], [0])
                self.assertEqual(json.loads(tool(**kwargs))["applied"], 2)
                self.assertEqual(call.call_count, 2)
                self.assertEqual(call.call_args.kwargs, {"actions": [action], "clipCount": 0})
        for tool, arg, key in ((self.server.add_markers_at_times, '[{"time":1}]', "markers"),
                               (self.server.blade_at_times, "[1]", "cuts")):
            receipt = {"status": "ok", "count": 1, "applied": 1, "completedIndices": [0], "skippedIndices": [],
                       key: [{"success": True, "time": 1, "timelineTime": 3601}]}
            with patch.object(self.bridge, "call", side_effect=[self.timeline_ready, receipt]) as call:
                self.assertEqual(json.loads(tool(arg)), receipt)
                self.assertEqual(next(iter(call.call_args.kwargs.values())), json.loads(arg))

    def test_scene_zero_and_single_use_ai_scene_plan(self):
        empty = {"status": "ok", "count": 0, "detectedCount": 1, "excludedCount": 1, "applied": 0,
                 "sceneChanges": [], "threshold": 0}
        plan = {"actions": [{"type": "scene_markers"}], "seekTimebase": "project", "planToken": "scene"}
        with patch.object(self.bridge, "guarded_call", side_effect=[empty, dict(empty, threshold=0.35),
                                                                   plan, dict(empty, threshold=0.35)]) as call:
            self.assertEqual(json.loads(self.server.blade_scene_changes(threshold=0)), empty)
            self.assertIn("Error:", self.server.mark_scene_changes(threshold=0))
            self.assertIn("sceneChanges", self.server.ai_command("scene markers"))
            self.assertEqual(call.call_args.kwargs["expectedPlanToken"], "scene")
            self.assertEqual(call.call_args_list[0].kwargs["threshold"], 0)

    blade_target = {"status": "ok", "sequenceHandle": "P", "revision": "layout", "frameRate": 50,
                    "startSeconds": 3600, "endSeconds": 3610}

    def test_beat_cuts_use_project_fps_and_respect_range_after_shift(self):
        with patch.object(self.server, "_run_structure_analyzer", return_value={"bars": [1, 2]}), \
                patch.object(self.bridge, "call", side_effect=[self.timeline_ready, self.blade_target, self.timeline_ready, {
                    "status": "ok", "applied": 1, "count": 1, "cuts": [{"success": True, "timelineTime": 3601.1}],
                    "completedIndices": [0], "skippedIndices": []}]) as call:
            self.assertIn("Applied 1/1", self.server.beat_sync_blade("音楽.wav", offset_frames=5, range_end=2))
        self.assertEqual(call.call_args_list[1].args, ("timeline.captureBladeTarget",))
        call.assert_called_with("timeline.bladeAtTimes", times=[1.1], expectedSequenceHandle="P",
                                expectedFrameRate=50, expectedRevision="layout")

    def test_live_beats_bind_before_analysis_even_at_zero_shift_and_never_retarget(self):
        def analyze(*args):
            self.assertEqual([c.args[0] for c in call.call_args_list], ["system.version", "timeline.captureBladeTarget"])
            return {"bars": [1]}

        for shift in (0, 5):
            with patch.object(self.bridge, "call", side_effect=[self.timeline_ready, self.blade_target, self.timeline_ready,
                                                               {"error": "layout switched"}]) as call, \
                    patch.object(self.server, "_run_structure_analyzer", side_effect=analyze):
                result = self.server.beat_sync_blade("song.wav", offset_frames=shift)
                self.assertIsInstance(result, self.server.FailedResult)
                self.assertIn("layout switched", result)
                call.assert_called_with("timeline.bladeAtTimes", times=[1 + shift / 50], expectedSequenceHandle="P",
                                        expectedFrameRate=50, expectedRevision="layout")
                self.assertEqual(call.call_count, 4)
        for replies in ([{"capabilities": {"guardedTimelineActions": True}}],
                        [self.timeline_ready, dict(self.blade_target, revision="")]):
            with patch.object(self.bridge, "call", side_effect=replies), \
                    patch.object(self.server, "_run_structure_analyzer") as helper:
                self.assertIsInstance(self.server.beat_sync_blade("song.wav"), self.server.FailedResult)
                helper.assert_not_called()
        with patch.object(self.bridge, "call") as call, \
                patch.object(self.server, "_run_structure_analyzer", return_value={"bars": [1]}):
            self.assertIn("DRY RUN", self.server.beat_sync_blade("song.wav", dry_run=True))
            call.assert_not_called()

    def test_audio_failures_report_helper_json_stderr_or_exit_status(self):
        for stdout, stderr, detail in [('{"error":"No audio tracks"}', "", "No audio tracks"),
                                       ("", "decoder failed", "decoder failed"), ("", "", "exit status 7")]:
            result = Mock(returncode=7, stdout=stdout, stderr=stderr)
            with self.subTest(detail=detail), patch.object(self.server, "_find_audio_analysis_tool", return_value="helper"), \
                    patch("subprocess.run", return_value=result):
                self.assertIn(detail, self.server.detect_beats("unsupported.mp4"))
                self.assertIn(detail, self.server.analyze_song_structure("unsupported.mp4"))
