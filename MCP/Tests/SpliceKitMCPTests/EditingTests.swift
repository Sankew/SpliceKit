import CryptoKit
import Darwin
import Foundation
import MCP
import Testing
@testable import SpliceKitMCP

private func arguments(_ name: String, _ values: [String: Value] = [:]) throws -> Arguments {
    let catalog = try ToolCatalog.load()
    let tool = try #require(catalog.tools.first { $0.name == name })
    return try Arguments(values, for: tool)
}

private func reply(_ id: Int, _ result: Value) -> Value {
    ["jsonrpc": "2.0", "id": .int(id), "result": result]
}

/// Supply a finite stream of replies and record every request without touching Final Cut Pro.
private func recordedRequests(replies: [Value], inspectWire: ((Data) throws -> Void)? = nil,
                              operation: (Bridge) async throws -> Void) async throws -> [Value] {
    var sockets = [Int32](repeating: -1, count: 2)
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw POSIXError(.ENOTCONN) }
    let client = FileHandle(fileDescriptor: sockets[0], closeOnDealloc: true)
    let peer = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
    // The bridge may close its descriptor during the lost-reply test.
    let bridgeSocket = dup(client.fileDescriptor)
    guard bridgeSocket >= 0 else { throw POSIXError(.EMFILE) }
    let bridge = Bridge(connectedSocket: bridgeSocket)
    let encoder = JSONEncoder()
    for reply in replies {
        var data = try encoder.encode(reply)
        data.append(10)
        try peer.write(contentsOf: data)
    }
    shutdown(peer.fileDescriptor, SHUT_WR)
    try await operation(bridge)
    shutdown(client.fileDescriptor, SHUT_WR)
    let recorded = try peer.readToEnd() ?? Data()
    try inspectWire?(recorded)
    return try recorded.split(separator: 10).map { try JSONDecoder().decode(Value.self, from: $0) }
}

@Test func catalogHasUniqueEditingToolsResourcesAndPrompts() throws {
    let catalog = try ToolCatalog.load()
    #expect(catalog.tools.count == Set(catalog.tools.map(\.name)).count)
    #expect(catalog.resources.count == 10)
    #expect(catalog.prompts.count == 7)
    for name in ["open_project", "generate_captions", "get_timeline_clips", "export_otio", "detect_beats"] {
        #expect(catalog.tools.contains { $0.name == name })
    }
    for prompt in catalog.prompts {
        #expect(try !editingPrompt(prompt.name, arguments: [:]).isEmpty)
    }
}

@Test func toolArgumentsPreserveDefaultsAndValidateTypes() throws {
    let timeline = try arguments("get_timeline_clips")
    #expect(try editingRequest("get_timeline_clips", timeline)?.parameters["limit"] == .int(100))
    #expect(throws: ToolFailure.self) { try arguments("get_timeline_clips", ["limit": "100"]) }
    #expect(throws: ToolFailure.self) { try arguments("seek_to_time") }
    let edit = try arguments("timeline_navigation_action", ["action": "delete"])
    #expect(throws: ToolFailure.self) { try editingRequest("timeline_navigation_action", edit) }
}

@Test func timedVolumeRequiresSupportAndAConfirmedWriteWithoutFallback() async throws {
    let name = "set_inspector_property"
    let args = try arguments(name, ["property": "volume", "value": 0.5, "at_playhead": true, "clip_handle": "obj_1"])
    let ready = reply(1, ["capabilities": ["volumeAtPlayhead": true, "volumeKeyframeVerified": true,
                                             "volumeCurveVerified": true]])
    let confirmed: Value = ["status": "ok", "property": "volume", "atPlayhead": true, "keyframeVerified": true,
                            "value": 0.5, "clipHandle": "obj_1", "volumeCurveVerified": true,
                            "playheadTime": ["seconds": 5], "localTime": ["seconds": 2]]
    let requests = try await recordedRequests(replies: [ready, reply(2, confirmed)]) { bridge in
        let text = try await EditingWorkflows(bridge: bridge).call(name, args)
        #expect(try Value.string(text).decodedJSON() == confirmed)
    }
    #expect(requests.map { $0["method"].text } == ["system.version", "inspector.set"])
    #expect(requests.last?["params"] == ["property": "volume", "value": 0.5, "atPlayhead": true, "clipHandle": "obj_1"])
    var unverified = confirmed.fields
    unverified.removeValue(forKey: "keyframeVerified")
    var missingCurve = confirmed.fields
    missingCurve.removeValue(forKey: "volumeCurveVerified")
    var wrongProperty = confirmed.fields
    wrongProperty["property"] = "opacity"
    for replies in [[reply(1, [:])], [reply(1, ["capabilities": ["volumeAtPlayhead": 1, "volumeKeyframeVerified": true]])],
                    [reply(1, ["capabilities": ["volumeAtPlayhead": true]])],
                    [reply(1, ["capabilities": ["volumeAtPlayhead": true, "volumeKeyframeVerified": true]])],
                    [ready, reply(2, .object(missingCurve))],
                    [reply(1, ["capabilities": ["volumeAtPlayhead": true, "volumeKeyframeVerified": 1]])],
                    [ready, reply(2, .object(unverified))], [ready, reply(2, .object(wrongProperty))],
                    [ready, reply(2, ["status": "ok"])], [ready, reply(2, ["error": "lost reply"])]] {
        let failed = try await recordedRequests(replies: replies) { bridge in
            await #expect(throws: ToolFailure.self) { try await EditingWorkflows(bridge: bridge).call(name, args) }
        }
        #expect(failed.count == replies.count)
        #expect(failed.first?["method"] == "system.version")
    }
}

@Test func untimedVolumeKeepsExistingRequestAndInvalidTimedWritesStopLocally() async throws {
    let name = "set_inspector_property"
    let requests = try await recordedRequests(replies: [reply(1, ["status": "ok"])]) { bridge in
        let flow = EditingWorkflows(bridge: bridge)
        for value: Value in [-6, true, "0.5"] {
            let args = try arguments(name, ["property": "volume", "value": value, "at_playhead": true])
            await #expect(throws: ToolFailure.self) { try await flow.call(name, args) }
        }
        _ = try await flow.call(name, arguments(name, ["property": "volume", "value": 0.5]))
    }
    #expect(requests.count == 1)
    #expect(requests.first?["params"] == ["property": "volume", "value": 0.5])
}

@Test func inspectorRecoveryErrorsPreserveBothOutcomesWithoutReplay() async throws {
    let name = "set_inspector_property"
    let args = try arguments(name, ["property": "volume", "value": 0.25])
    for partial: Value in [false, true] {
        let data: Value = ["partial": partial, "error": "Inspect the curve"]
        let failure: Value = ["code": -32000, "message": "Gain rejected", "data": data]
        let requests = try await recordedRequests(replies: [["jsonrpc": "2.0", "id": 1, "error": failure]]) { bridge in
            do {
                _ = try await EditingWorkflows(bridge: bridge).call(name, args)
                Issue.record("Unexpected confirmation of a rejected gain write")
            } catch let error as ToolFailure {
                let parts = error.message.split(separator: "\n", maxSplits: 1)
                #expect(parts.first == "Gain rejected")
                let details = try #require(parts.last)
                #expect(try Value.string(String(details)).decodedJSON() == data)
            }
        }
        #expect(requests.map { $0["method"].text } == ["inspector.set"])
        #expect(requests.first?["params"] == ["property": "volume", "value": 0.25])
    }
}

@Test func transcriptReadsExposeTheRevisionAndEditsNeverRefreshItForTheCaller() async throws {
    let ready: Value = ["capabilities": ["transcriptRevision": true]]
    let cases: [(String, String, [String: Value], Value)] = [
        ("delete_transcript_words", "deleteWords", ["start_index": 1, "count": 2], ["status": "ok", "deletedWords": 2]),
        ("move_transcript_words", "moveWords", ["start_index": 1, "count": 2, "dest_index": 4], ["status": "ok", "movedWords": 2]),
        ("set_transcript_speaker", "setSpeaker", ["start_index": 1, "count": 2, "speaker": "A"],
         ["status": "ok", "startIndex": 1, "count": 2, "speaker": "A"]),
        ("delete_transcript_silences", "deleteSilences", [:], ["status": "ok", "deletedCount": 0, "totalSilences": 0])
    ]
    _ = try await recordedRequests(replies: [reply(1, ["revision": "r1"]), reply(2, ["revision": "r2"])]) { bridge in
        let flow = EditingWorkflows(bridge: bridge)
        let read = try await flow.call("get_transcript", arguments("get_transcript"))
        let search = try await flow.call("search_transcript", arguments("search_transcript", ["query": "word"]))
        #expect(read.contains("Revision: r1"))
        #expect(search.contains("Revision: r2"))
    }
    for (name, method, params, success) in cases {
        #expect(throws: ToolFailure.self) { try arguments(name, params) }
        var input = params
        input["expected_revision"] = "r2"
        let args = try arguments(name, input)
        let replies: [Value] = [reply(1, ready), reply(2, success), reply(3, ready),
                                ["id": 4, "error": ["message": "stale transcript"]]]
        let requests = try await recordedRequests(replies: replies) { bridge in
            let flow = EditingWorkflows(bridge: bridge)
            let result = try await flow.call(name, args)
            #expect(try Value.string(result).decodedJSON() == success)
            await #expect(throws: ToolFailure.self) { try await flow.call(name, args) }
        }
        #expect(requests.map { $0["method"].text } == ["system.version", "transcript." + method, "system.version", "transcript." + method])
        #expect(requests[1]["params"]["expectedRevision"] == "r2")
        #expect(requests[3]["params"]["expectedRevision"] == "r2")
    }
}

@Test func silenceEditFailuresPreserveIntermediateCutsAndNeverRetry() async throws {
    let name = "delete_transcript_silences"
    let args = try arguments(name, ["expected_revision": "r1"])
    let cases: [Value] = [["status": "partial", "lastError": "selection failed", "splits": 2, "deletedCount": 0],
                          ["status": "ok", "totalSilences": 2, "deletedCount": 0],
                          ["status": "ok", "totalSilences": 1, "deletedCount": true],
                          ["status": "ok", "uncertain": true, "totalSilences": 0, "deletedCount": 0]]
    for result in cases {
        let replies = [reply(1, ["capabilities": ["transcriptRevision": true]]), reply(2, result)]
        let requests = try await recordedRequests(replies: replies) { bridge in
            do {
                _ = try await EditingWorkflows(bridge: bridge).call(name, args)
                Issue.record("Expected an unconfirmed edit")
            } catch let failure as ToolFailure {
                #expect(try Value.string(failure.message).decodedJSON() == result)
            }
        }
        #expect(requests.count == 2)
    }
    let legacy = try await recordedRequests(replies: [reply(1, [:])]) { bridge in
        await #expect(throws: ToolFailure.self) { try await EditingWorkflows(bridge: bridge).call(name, args) }
    }
    #expect(legacy.count == 1)
}

private let timelineReady: Value = ["capabilities": ["guardedTimelineActions": true, "guardedTimelineActionsV2": true]]

private func guardedResult(_ repeats: [Int]) -> Value {
    let receipts: [Value] = repeats.enumerated().map { i, count in
        ["index": .int(i), "attempted": .int(count), "completed": .int(count), "confirmed": true, "uncertain": false]
    }
    return ["status": "ok", "guarded": true, "count": .int(repeats.count), "executed": .int(repeats.count),
            "results": .array(Array(repeating: "OK", count: repeats.count)), "receipts": .array(receipts),
            "completedIndices": .array(repeats.indices.map(Value.int)), "skippedIndices": []]
}

@Test func failedBatchReportsCompletedRepetitionsAndDoesNotReplay() async throws {
    let args = try arguments("batch_timeline_actions", ["actions": #"[{"action":"blade","repeat":2},{"action":"delete"}]"#])
    let partial: Value = ["status": "partial", "guarded": true, "executed": 0, "failedIndex": 0, "failedRepetition": 1,
                          "completedIndices": [], "skippedIndices": [1], "lastError": "lost reply",
                          "receipts": [["index": 0, "attempted": 2, "completed": 1, "confirmed": false, "uncertain": true]]]
    let requests = try await recordedRequests(replies: [reply(1, timelineReady), reply(2, partial)]) { bridge in
        do {
            _ = try await EditingWorkflows(bridge: bridge).call("batch_timeline_actions", args)
            Issue.record("Expected a partial failure")
        } catch let failure as ToolFailure {
            #expect(try Value.string(failure.message).decodedJSON() == partial)
        }
    }
    #expect(requests.map { $0["method"].text } == ["system.version", "timeline.batchActions"])
}

@Test func frameRoundedSeekAndVerifiedNativeActionSelectorsAreValid() async throws {
    let seek: Value = ["status": "ok", "verified": true, "seconds": 2.003, "actualTime": 2, "time": ["seconds": 2]]
    let replies = [reply(1, seek), reply(2, timelineReady), reply(3, ["status": "ok", "action": "selectClipAtPlayhead:"]),
                   reply(4, timelineReady), reply(5, ["status": "ok", "action": "selectClipAtPlayhead:", "verified": true])]
    let requests = try await recordedRequests(replies: replies) { bridge in
        let flow = EditingWorkflows(bridge: bridge)
        _ = try await flow.call("seek_to_time", arguments("seek_to_time", ["seconds": 2.003]))
        let args = try arguments("timeline_navigation_action", ["action": "selectClipAtPlayhead"])
        await #expect(throws: ToolFailure.self) { try await flow.call("timeline_navigation_action", args) }
        _ = try await flow.call("timeline_navigation_action", args)
    }
    #expect(requests.count == 5)
}

@Test func batchPreflightsTailAndRequiresVerifiedSelectionWithoutFallback() async throws {
    let name = "batch_timeline_actions"
    let plan = #"[{"action":"selectClipAtPlayhead"},{"action":"delete"}]"#
    let cases: [(String, [Value])] = [
        (#"[{"action":"blade"},{"action":"delete","repeat":false}]"#, []),
        (#"[{"action":"blade"},{"type":"wait","repeat":"oops"}]"#, []),
        (#"[{"action":"blade"},{"type":"wait","seconds":11}]"#, []),
        (plan, [reply(1, ["capabilities": ["guardedTimelineActions": 1]])]),
        (plan, [reply(1, timelineReady), reply(2, ["status": "ok"])]),
        (plan, [reply(1, timelineReady), reply(2, ["status": "cancelled"])]),
        (plan, [reply(1, timelineReady), reply(2, ["status": "error", "lastError": "selection ignored"])])
    ]
    for (actions, replies) in cases {
        let requests = try await recordedRequests(replies: replies) { bridge in
            let args = try arguments(name, ["actions": .string(actions)])
            await #expect(throws: ToolFailure.self) { try await EditingWorkflows(bridge: bridge).call(name, args) }
        }
        #expect(requests.count == replies.count)
        #expect(!requests.contains { $0["params"]["action"] == "delete" })
    }
    for (key, value) in [("confirmed", Value.bool(false)), ("uncertain", true), ("completed", 0), ("index", 1)] {
        var result = guardedResult([1, 1]).fields
        var receipts = result["receipts"]!.list
        var first = receipts[0].fields
        first[key] = value
        receipts[0] = .object(first)
        result["receipts"] = .array(receipts)
        let requests = try await recordedRequests(replies: [reply(1, timelineReady), reply(2, .object(result))]) { bridge in
            let args = try arguments(name, ["actions": .string(plan)])
            await #expect(throws: ToolFailure.self) { try await EditingWorkflows(bridge: bridge).call(name, args) }
        }
        #expect(requests.count == 2)
    }
}

@Test func batchDecoderRefusesRangedDeletesAndDuplicateOrConflictingKeysBeforeDispatch() async throws {
    let name = "batch_timeline_actions"
    let invalid = [
        #"{"type":"timeline","action":"delete","start":2,"end":4}"#,
        #"{"action":"delete","freezeExtend":false}"#,
        #"{"type":"playback","action":"nextFrame","seconds":3}"#,
        #"{"type":"wait","seconds":1,"action":"delete"}"#,
        #"{"type":"seek","seconds":1,"offset":2}"#,
        #"{"type":"effect","name":"Blur","effectID":"other"}"#,
        #"{"type":"effect","name":"Blur","freezeExtend":true}"#,
        #"{"type":"transition","name":"Flow","freezeExtend":false,"freezeExtend":true}"#,
        #"{"type":"repeat_pattern","repeat":1,"actions":[{"action":"delete"}]}"#,
        #"{"type":"repeat_pattern","count":1,"actions":[{"action":"delete","end":4}]}"#,
        #"{"type":"repeat_pattern","actions":[{"action":"delete","repeat":1,"repeat":2}]}"#,
        #"{"action":"copy","action":"delete"}"#,
        #"{"action":"copy","\u0061ction":"delete"}"#
    ]
    for tail in invalid {
        let rejected = try await recordedRequests(replies: []) { bridge in
            let flow = EditingWorkflows(bridge: bridge)
            let source = #"[{"action":"blade"},"# + tail + "]"
            let args = try arguments(name, ["actions": .string(source)])
            await #expect(throws: ToolFailure.self) { try await flow.call(name, args) }
        }
        #expect(rejected.isEmpty)
    }
    let rejected = try await recordedRequests(replies: []) { bridge in
        let flow = EditingWorkflows(bridge: bridge)
        let conflicting = try arguments("batch_apply_effect", ["name": "Blur", "effectID": "other"])
        await #expect(throws: ToolFailure.self) { try await flow.call("batch_apply_effect", conflicting) }
    }
    #expect(rejected.isEmpty)
    let selection: Value = [["type": "timeline", "action": "selectClipAtPlayhead", "repeat": 1],
                            ["type": "timeline", "action": "delete", "repeat": 1]]
    let effect: Value = ["type": "effect", "effectID": #"id:"quoted"\:end"#]
    let inputs: [(String, Value)] = [
        (#"[{"action":"selectClipAtPlayhead"},{"action":"delete"}]"#, selection),
        (#"[{"type":"repeat_pattern","count":2,"actions":[{"type":"effect","effectID":"id:\"quoted\"\\:end"}]}]"#, [effect, effect])
    ]
    for (source, expected) in inputs {
        let requests = try await recordedRequests(replies: [reply(1, timelineReady), reply(2, guardedResult([1, 1]))]) { bridge in
            let args = try arguments(name, ["actions": .string(source)])
            let text = try await EditingWorkflows(bridge: bridge).call(name, args)
            #expect(text.contains("Executed 2 actions"))
        }
        #expect(requests.map { $0["method"].text } == ["system.version", "timeline.batchActions"])
        #expect(requests.last?["params"]["actions"] == expected)
    }
}

@Test func aiEffectPlanIsSingleUseAndGemmaIsExplicit() async throws {
    let effect: Value = ["type": "effect", "name": "Blur"]
    let plan: Value = ["seekTimebase": "project", "planToken": "once", "actions": [["type": "repeat_pattern", "count": 2, "actions": [effect]]]]
    let args = try arguments("ai_command", ["query": "blur"])
    for reason in ["selection ignored", "project changed", "token consumed"] {
        let replies: [Value] = [reply(1, timelineReady), reply(2, plan), reply(3, timelineReady),
                                ["id": 4, "error": ["message": .string(reason)]]]
        let requests = try await recordedRequests(replies: replies) { bridge in
            await #expect(throws: ToolFailure.self) { try await EditingWorkflows(bridge: bridge).call("ai_command", args) }
        }
        #expect(requests.map { $0["method"].text } == ["system.version", "command.ai", "system.version", "timeline.batchActions"])
        #expect(requests[1]["params"]["engine"] == "standard")
        #expect(requests[3]["params"]["expectedPlanToken"] == "once")
        #expect(requests[3]["params"]["actions"] == [effect, effect])
    }
    let missing = try await recordedRequests(replies: [reply(1, timelineReady), reply(2, ["actions": [effect]])]) { bridge in
        await #expect(throws: ToolFailure.self) { try await EditingWorkflows(bridge: bridge).call("ai_command", args) }
    }
    #expect(missing.count == 2)
    let gemma = try await recordedRequests(replies: [reply(1, timelineReady), reply(2, ["summary": "done"]),
                                                     reply(3, timelineReady), reply(4, ["status": "partial", "steps": [1]])]) { bridge in
        let flow = EditingWorkflows(bridge: bridge)
        let explicit = try arguments("ai_command_gemma", ["query": "blur", "model": "model"])
        let success = try await flow.call("ai_command_gemma", explicit)
        #expect(success == "done")
        await #expect(throws: ToolFailure.self) { try await flow.call("ai_command_gemma", explicit) }
    }
    #expect(gemma.map { $0["method"].text } == ["system.version", "command.aiGemma", "system.version", "command.aiGemma"])
}

@Test func projectSeekAndDependentNavigationRequireCurrentGuardsAndCompletePlans() async throws {
    let steps: Value = [["type": "seek", "seconds": 3], ["type": "timeline", "action": "blade", "repeat": 1]]
    let old: Value = ["capabilities": ["guardedTimelineActions": true]]
    let legacy = try await recordedRequests(replies: (1...4).map { reply($0, old) }) { bridge in
        let flow = EditingWorkflows(bridge: bridge)
        await #expect(throws: ToolFailure.self) { try await flow.aiCommand("remove first 2s") }
        let gemma = try arguments("ai_command_gemma", ["query": "cut"])
        await #expect(throws: ToolFailure.self) { try await flow.call("ai_command_gemma", gemma) }
        await #expect(throws: ToolFailure.self) { try await flow.guardedActions([["type": "seek", "seconds": 2], ["action": "delete"]]) }
        let transition = try arguments("apply_transition", ["name": "Flow"])
        await #expect(throws: ToolFailure.self) { try await flow.call("apply_transition", transition) }
    }
    #expect(legacy.map { $0["method"].text } == Array(repeating: "system.version", count: 4))
    for bad: Value in [["actions": steps, "planToken": "one"],
                       ["actions": steps, "planToken": "one", "seekTimebase": "absolute"],
                       ["actions": [["type": "unknown"], ["action": "delete"]], "planToken": "one", "seekTimebase": "project"],
                       ["error": "ambiguous removal"]] {
        let refused = try await recordedRequests(replies: [reply(1, timelineReady), reply(2, bad)]) { bridge in
            await #expect(throws: ToolFailure.self) { try await EditingWorkflows(bridge: bridge).aiCommand("remove first 2s") }
        }
        #expect(refused.count == 2)
    }
    let plan: Value = ["actions": steps, "planToken": "one", "seekTimebase": "project"]
    let requests = try await recordedRequests(replies: [reply(1, timelineReady), reply(2, plan), reply(3, timelineReady),
                                                        reply(4, guardedResult([1, 1]))]) { bridge in
        let result = try await EditingWorkflows(bridge: bridge).aiCommand("cut at 3s")
        #expect(result.contains("AI executed 2"))
    }
    #expect(requests.last?["params"] == ["actions": steps, "expectedPlanToken": "one"])
}

@Test func transitionRequestsKeepFalseAndReportTimingOrPromptFailures() async throws {
    let good: Value = ["status": "ok", "freezeExtendRequested": false, "freezeExtended": false,
                       "timingChanged": false, "rippleTrimmed": false, "durationBefore": 10, "durationAfter": 10]
    let trim: Value = .object(good.fields.merging(["status": "partial", "lastError": "Trim", "timingChanged": true,
                                                  "rippleTrimmed": true, "durationAfter": 9]) { _, new in new })
    for choice: Value in [.null, false, true] {
        var fields = good.fields
        fields["freezeExtendRequested"] = choice.isNull ? true : choice
        let requests = try await recordedRequests(replies: [reply(1, timelineReady), reply(2, .object(fields))]) { bridge in
            var input: [String: Value] = ["name": "Flow"]
            if !choice.isNull { input["freeze_extend"] = choice }
            let text = try await EditingWorkflows(bridge: bridge).call("apply_transition", arguments("apply_transition", input))
            #expect(try Value.string(text).decodedJSON() == .object(fields))
        }
        #expect(requests.last?["params"]["freezeExtend"] == fields["freezeExtendRequested"])
    }
    for result in [trim, Value.object(good.fields.merging(["promptObserved": true]) { _, new in new })] {
        let requests = try await recordedRequests(replies: [reply(1, timelineReady), reply(2, result)]) { bridge in
            let args = try arguments("apply_transition", ["name": "Flow", "freeze_extend": false])
            do {
                _ = try await EditingWorkflows(bridge: bridge).call("apply_transition", args)
                Issue.record("Transition timing or prompt ignored")
            } catch let failure as ToolFailure {
                #expect(try Value.string(failure.message).decodedJSON() == result)
            }
        }
        #expect(requests.count == 2)
    }
    let step: Value = ["type": "transition", "name": "Flow", "freezeExtend": false]
    for receipt in [good, trim] {
        let success = guardedResult([1])
        var batch = success.fields
        let first = try #require(success["receipts"].list.first)
        batch["receipts"] = [.object(first.fields.merging(receipt.fields) { _, new in new })]
        let requests = try await recordedRequests(replies: [reply(1, timelineReady), reply(2, .object(batch))]) { bridge in
            let flow = EditingWorkflows(bridge: bridge)
            if receipt == good {
                let text = try await flow.guardedActions([step])
                #expect(try Value.string(text).decodedJSON() == .object(batch))
            } else {
                await #expect(throws: ToolFailure.self) { try await flow.guardedActions([step]) }
            }
        }
        #expect(requests.count == 2 && requests.last?["params"]["actions"] == [step])
    }
}

@Test func aConsumedPlanStopsWithoutAnIndependentFallback() async throws {
    let plan: Value = ["seekTimebase": "project", "planToken": "once", "actions": [["type": "effect", "name": "Blur"]]]
    let replies: [Value] = [reply(1, timelineReady), reply(2, plan), reply(3, timelineReady), reply(4, guardedResult([1])),
                            reply(5, timelineReady), reply(6, plan), reply(7, timelineReady),
                            ["id": 8, "error": ["message": "token consumed"]], reply(9, timelineReady), reply(10, ["status": "ok"])]
    let requests = try await recordedRequests(replies: replies) { bridge in
        let flow = EditingWorkflows(bridge: bridge)
        let args = try arguments("ai_command", ["query": "blur"])
        let result = try await flow.call("ai_command", args)
        #expect(result.contains("AI executed 1"))
        await #expect(throws: ToolFailure.self) { try await flow.call("ai_command", args) }
        let select = try arguments("execute_command", ["action": "selectClipAtPlayhead", "type": "timeline"])
        await #expect(throws: ToolFailure.self) { try await flow.call("execute_command", select) }
    }
    let batch = ["system.version", "command.ai", "system.version", "timeline.batchActions"]
    #expect(requests.map { $0["method"].text } == batch + batch + ["system.version", "timeline.action"])
    #expect(requests[3]["params"]["expectedPlanToken"] == "once")
    #expect(requests[7]["params"]["expectedPlanToken"] == "once")
}

@Test func commandToolsCheckSiblingFieldsBeforeProjectionAndKeepPreviews() async throws {
    let rejected: [(String, [String: Value])] = [
        ("timeline_destructive_action", ["action": "delete", "start": 2, "end": 4]),
        ("timeline_action", ["action": "delete", "start": 2, "dry_run": true]),
        ("execute_command", ["action": "delete", "end": 4]),
        ("execute_command", ["action": "delete", "type": "timeline", "freeze_extend": false]),
        ("execute_command", ["action": "addTransition", "freezeExtend": false]),
        ("execute_command", ["action": "playPause", "type": "playback", "dry_run": true]),
        ("timeline_navigation_action", ["action": "nextEdit", "dry_run": true]),
        ("history_action", ["action": "undo", "start": 2]),
        ("execute_command", ["action": " "])
    ]
    let refused = try await recordedRequests(replies: []) { bridge in
        let flow = EditingWorkflows(bridge: bridge)
        for (name, values) in rejected {
            let args = try arguments(name, values)
            #expect(throws: ToolFailure.self) { try editingRequest(name, args) }
            await #expect(throws: ToolFailure.self) { try await flow.call(name, args) }
        }
    }
    #expect(refused.isEmpty)
    #expect(throws: ToolFailure.self) { try arguments("timeline_action", ["action": "delete", "dry_run": "true"]) }

    let preview: Value = ["dry_run": true, "would_fire": true, "selector": "delete:"]
    let edit: Value = ["status": "ok", "action": "delete:"]
    let transition: Value = ["status": "ok", "freezeExtendRequested": false, "freezeExtended": false, "rippleTrimmed": false,
                             "timingChanged": false, "durationBefore": 10, "durationAfter": 10]
    var extended = transition.fields
    extended["freezeExtendRequested"] = true
    let replies = [reply(1, preview), reply(2, preview), reply(3, edit), reply(4, edit), reply(5, ["status": "ok"]),
                   reply(6, timelineReady), reply(7, transition), reply(8, timelineReady), reply(9, .object(extended)),
                   reply(10, preview)]
    let requests = try await recordedRequests(replies: replies) { bridge in
        let flow = EditingWorkflows(bridge: bridge)
        _ = try await flow.call("execute_command", arguments("execute_command", ["action": "delete", "dry_run": true]))
        _ = try await flow.call("timeline_destructive_action",
                                arguments("timeline_destructive_action", ["action": "delete", "dry_run": true]))
        // An ordinary edit reply never confirms a preview.
        let check = try arguments("timeline_action", ["action": "delete", "dry_run": true])
        await #expect(throws: ToolFailure.self) { try await flow.call("timeline_action", check) }
        _ = try await flow.call("execute_command", arguments("execute_command", ["action": "delete"]))
        _ = try await flow.call("execute_command", arguments("execute_command", ["action": "playPause", "type": "playback"]))
        _ = try await flow.call("execute_command",
                                arguments("execute_command", ["action": "addTransition", "freeze_extend": false]))
        let all = try arguments("timeline_action", ["action": "addTransitionToAll", "freeze_extend": false])
        await #expect(throws: ToolFailure.self) { try await flow.call("timeline_action", all) }
        // A selection preview keeps dry_run and needs no guarded probe.
        _ = try await flow.call("execute_command",
                                arguments("execute_command", ["action": "selectClipAtPlayhead", "dry_run": true]))
    }
    #expect(requests.map { $0["method"].text } == ["timeline.action", "timeline.action", "timeline.action", "timeline.action",
                                                   "command.execute", "system.version", "timeline.action",
                                                   "system.version", "timeline.action", "timeline.action"])
    #expect(requests[9]["params"] == ["action": "selectClipAtPlayhead", "type": "timeline", "dry_run": true])
    #expect(requests[0]["params"] == ["action": "delete", "type": "timeline", "dry_run": true])
    #expect(requests[1]["params"] == ["action": "delete", "dry_run": true])
    #expect(requests[2]["params"] == ["action": "delete", "dry_run": true])
    #expect(requests[3]["params"] == ["action": "delete", "type": "timeline"])
    #expect(requests[4]["params"] == ["action": "playPause", "type": "playback"])
    #expect(requests[6]["params"] == ["action": "addTransition", "type": "timeline", "freezeExtend": false])
    #expect(requests[8]["params"] == ["action": "addTransitionToAll", "dry_run": false, "freezeExtend": false])
}

@Test func clipTraversalRequiresOneConfirmedReceiptPerClip() async throws {
    let cases: [(String, [String: Value], Value)] = [
        ("batch_apply_effect", ["effectID": "blur"], ["type": "effect", "effectID": "blur"]),
        ("batch_color_correct", [:], ["type": "timeline", "action": "addColorBoard"])
    ]
    for (name, input, entry) in cases {
        let failure: Value = ["status": "partial", "failedIndex": 1, "lastError": "selection ignored", "completedIndices": [0]]
        let replies = [reply(1, timelineReady), reply(2, failure), reply(3, timelineReady), reply(4, guardedResult([1, 1]))]
        let requests = try await recordedRequests(replies: replies) { bridge in
            let flow = EditingWorkflows(bridge: bridge)
            let args = try arguments(name, input)
            await #expect(throws: ToolFailure.self) { try await flow.call(name, args) }
            let report = try await flow.call(name, args)
            #expect(try Value.string(report).decodedJSON()["applied"] == 2)
        }
        #expect(requests.count == 4)
        #expect(requests[3]["params"] == ["actions": [entry], "clipCount": 0])
    }
}

@Test func zeroSceneThresholdAndStandaloneScenePlansRequireAnExactEcho() async throws {
    let empty: Value = ["status": "ok", "count": 0, "detectedCount": 1, "excludedCount": 1, "applied": 0,
                        "sceneChanges": [], "threshold": 0]
    var other = empty.fields
    other["threshold"] = 0.35
    let plan: Value = ["actions": [["type": "scene_markers"]], "seekTimebase": "project", "planToken": "scene"]
    let replies = [reply(1, timelineReady), reply(2, empty), reply(3, timelineReady), reply(4, .object(other)),
                   reply(5, timelineReady), reply(6, plan), reply(7, timelineReady), reply(8, .object(other))]
    let requests = try await recordedRequests(replies: replies) { bridge in
        let flow = EditingWorkflows(bridge: bridge)
        let args = try arguments("mark_scene_changes", ["threshold": 0])
        _ = try await flow.call("mark_scene_changes", args)
        await #expect(throws: ToolFailure.self) { try await flow.call("mark_scene_changes", args) }
        _ = try await flow.call("ai_command", arguments("ai_command", ["query": "scene markers"]))
    }
    #expect(requests[1]["params"]["threshold"] == 0)
    #expect(requests.last?["params"]["expectedPlanToken"] == "scene")
}

@Test func partialEditsKeepWarningsAndDoNotConfirmCompletion() async throws {
    let cases: [(String, [String: Value], Value, String)] = [
        ("import_srt_as_markers", ["srt_content": "1\n00:00:01,000 --> 00:00:02,000\nName"],
         ["status": "partial", "applied": 1, "count": 1, "failedIndex": 0, "completedIndices": [], "skippedIndices": [],
          "markers": [["success": true, "warning": "name unverified"]]], "name unverified"),
        ("batch_export", [:], ["status": "partial", "exported": 1, "total": 2,
                              "clips": [["status": "queued"], ["error": "bad range"]]], "bad range"),
        ("blade_at_times", ["times": "[1]"], ["status": "ok", "count": 1, "applied": 0,
                                              "cuts": [["success": false, "error": "no blade"]]], "no blade"),
        ("mixer_set_all_volumes", ["volumes": [["handle": "h", "volumeDB": -6]]],
         ["ok": true, "results": [["error": "bad handle"]]], "bad handle")
    ]
    for (name, input, result, detail) in cases {
        let guarded = name == "import_srt_as_markers" || name == "blade_at_times"
        let replies = guarded ? [reply(1, timelineReady), reply(2, result)] : [reply(1, result)]
        let requests = try await recordedRequests(replies: replies) { bridge in
            let args = try arguments(name, input)
            do {
                _ = try await EditingWorkflows(bridge: bridge).call(name, args)
                Issue.record("Unexpected success for \(name)")
            } catch let error as ToolFailure {
                #expect(error.message.contains(detail))
            }
        }
        #expect(requests.count == replies.count)
    }
    let queued: Value = ["status": "queued", "total": 1, "exported": 1, "queueConfirmed": true,
                         "clips": [["status": "queued", "success": true, "queueConfirmed": true]],
                         "completedIndices": [0], "skippedIndices": []]
    _ = try await recordedRequests(replies: [reply(1, queued)]) { bridge in
        let result = try await EditingWorkflows(bridge: bridge).call("batch_export", arguments("batch_export"))
        #expect(try Value.string(result).decodedJSON() == queued)
    }
}

@Test func firstSplitAndPendingQueueKeepDisjointDiagnosticsWithoutReplay() async throws {
    for share in [false, true] {
        let change: Value = ["stage": share ? "queue" : "blade", "index": 0, "files": share ? ["A.mov"] : []]
        let entry: Value = ["index": 0, "success": false, "attempted": true, "uncertain": true, "attemptedChange": change]
        var pending: [String: Value] = ["status": "partial", "attemptedIndices": [0], "uncertainIndices": [0],
                                        "failedIndex": 0, "skippedIndices": [1], "completedIndices": [], "uncertain": true,
                                        "attemptedChange": change, "lastError": "inspection required"]
        pending[share ? "total" : "count"] = 2
        pending[share ? "exported" : "applied"] = 0
        pending[share ? "clips" : "cuts"] = [entry]
        let reports = share ? [reply(1, .object(pending))] : [reply(1, timelineReady), reply(2, .object(pending))]
        let requests = try await recordedRequests(replies: reports) { bridge in
            let name = share ? "batch_export" : "blade_at_times"
            let args = try arguments(name, share ? [:] : ["times": "[1,2]"])
            do {
                _ = try await EditingWorkflows(bridge: bridge).call(name, args)
                Issue.record("Pending write reported success")
            } catch let failure as ToolFailure {
                #expect(try Value.string(failure.message).decodedJSON() == .object(pending))
            }
        }
        #expect(requests.count == reports.count)
    }
    let split: Value = ["status": "partial", "count": 3, "applied": 1, "completedIndices": [0], "attemptedIndices": [0, 1],
                        "uncertainIndices": [1], "skippedIndices": [2], "failedIndex": 1, "uncertain": true,
                        "verifiedChanges": [["stage": "blade", "timelineTime": 3601]],
                        "attemptedChange": ["stage": "blade", "timelineTime": 3602], "lastError": "unconfirmed split"]
    let cuts = try await recordedRequests(replies: [reply(1, timelineReady), reply(2, split)]) { bridge in
        do {
            _ = try await bridge.call(BridgeRequest("timeline.bladeAtTimes", ["times": [1, 2, 3]]))
            Issue.record("Unconfirmed split reported success")
        } catch let failure as ToolFailure {
            #expect(try Value.string(failure.message).decodedJSON() == split)
        }
    }
    #expect(cuts.count == 2)
    let old: Value = ["status": "partial", "attemptedIndex": 0, "attemptedFiles": ["A.mov"], "uncertain": true,
                      "completedIndices": [], "skippedIndices": [0, 1], "exported": 0, "total": 2]
    let late: Value = ["status": "partial", "exported": 1, "queueConfirmed": false, "uncertainIndices": [0],
                       "clips": [["status": "queued", "warning": "late", "uncertain": true, "queueConfirmed": false]],
                       "attemptedChange": ["stage": "queue", "index": 0, "files": ["A.mov"]]]
    for result in [old, late] {
        let requests = try await recordedRequests(replies: [reply(1, result)]) { bridge in
            do {
                _ = try await bridge.call(BridgeRequest("timeline.batchExport"))
                Issue.record("Unconfirmed queue reported success")
            } catch let failure as ToolFailure {
                if result == old {
                    let report = try Value.string(failure.message).decodedJSON()
                    #expect(report["attemptedIndices"] == [0] && report["uncertainIndices"] == [0])
                    #expect(report["skippedIndices"] == [1] && report["attemptedFiles"] == ["A.mov"])
                } else {
                    #expect(failure.message.contains("submitted and unconfirmed") && failure.message.contains("attemptedChange"))
                }
            }
        }
        #expect(requests.count == 1)
    }
    let good: Value = ["status": "ok", "count": 2, "applied": 2, "completedIndices": [1, 0], "skippedIndices": [],
                       "attemptedIndices": [1, 0], "uncertainIndices": [],
                       "cuts": [["success": true, "timelineTime": 3601], ["success": true, "timelineTime": 3602]]]
    for changes: [String: Value] in [[:], ["uncertainIndices": [1]], ["attemptedIndices": [1, 1]]] {
        let result = Value.object(good.fields.merging(changes) { _, new in new })
        let requests = try await recordedRequests(replies: [reply(1, timelineReady), reply(2, result)]) { bridge in
            let request = BridgeRequest("timeline.bladeAtTimes", ["times": [2, 1]])
            if changes.isEmpty {
                let received = try await bridge.call(request)
                #expect(received == good)
            } else {
                await #expect(throws: ToolFailure.self) { try await bridge.call(request) }
            }
        }
        #expect(requests.count == 2)
    }
}

@Test func mixerAcceptsReadbackAndRejectsContradictorySuccess() async throws {
    let single: Value = ["ok": true, "handle": "h", "volumeLinear": 0.501187, "volumeDB": -6]
    let batch: Value = ["ok": true, "results": [single]]
    let replies = [reply(1, single), reply(2, batch),
                   reply(3, ["ok": true, "partial": true, "volumeLinear": 0.501187, "volumeDB": -6]),
                   reply(4, ["ok": true, "warning": "unconfirmed", "results": [single]])]
    let requests = try await recordedRequests(replies: replies) { bridge in
        let change = BridgeRequest("mixer.setVolume", ["handle": "h", "volumeDB": -6])
        let group = BridgeRequest("mixer.setAllVolumes", ["volumes": [["handle": "h", "volumeDB": -6]]])
        let one = try await bridge.call(change)
        let all = try await bridge.call(group)
        #expect(one == single && all == batch)
        await #expect(throws: ToolFailure.self) { try await bridge.call(change) }
        await #expect(throws: ToolFailure.self) { try await bridge.call(group) }
    }
    #expect(requests.count == 4)
}

@Test func mixerRollbackErrorsPreserveAffectedIndicesAndNeverReplay() async throws {
    let data: Value = ["status": "partial", "partial": true, "failedIndex": 1,
                       "completedIndices": [], "skippedIndices": [2],
                       "results": [["ok": false, "status": "restored"],
                                   ["ok": false, "status": "unconfirmed", "error": "restore failed"],
                                   ["ok": false, "status": "skipped"]]]
    let failure: Value = ["code": -32000, "message": "Rollback failed", "data": data]
    let replies: [Value] = [["id": 1, "error": failure], ["id": 2, "error": failure],
                            ["id": 3, "error": ["code": -32000, "message": "Handle not found"]]]
    let requests = try await recordedRequests(replies: replies) { bridge in
        let flow = EditingWorkflows(bridge: bridge)
        let single = try arguments("mixer_set_volume", ["handle": "h", "volume_db": -6])
        let batch = try arguments("mixer_set_all_volumes", ["volumes": [["handle": "h", "volumeDB": -6]]])
        for (name, args) in [("mixer_set_volume", single), ("mixer_set_all_volumes", batch)] {
            do {
                _ = try await flow.call(name, args)
                Issue.record("Unexpected success")
            } catch let error as ToolFailure {
                let parts = error.message.split(separator: "\n", maxSplits: 1)
                #expect(parts.first == "Rollback failed")
                let details = try #require(parts.last)
                #expect(try Value.string(String(details)).decodedJSON() == data)
            }
        }
        do {
            _ = try await flow.call("mixer_set_volume", single)
            Issue.record("Unexpected success")
        } catch let error as ToolFailure { #expect(error.message == "Handle not found") }
    }
    #expect(requests.map { $0["method"].text } == ["mixer.setVolume", "mixer.setAllVolumes", "mixer.setVolume"])
}

@Test func submittedSharesRequireASeparateAcknowledgement() async throws {
    for flag: Value in [.null, false] {
        let result: Value = ["status": "queued", "exported": 1, "total": 1, "queueConfirmed": flag,
                             "completedIndices": [0], "skippedIndices": [],
                             "clips": [["status": "queued", "success": true, "queueConfirmed": flag]]]
        let requests = try await recordedRequests(replies: [reply(1, result)]) { bridge in
            do {
                _ = try await EditingWorkflows(bridge: bridge).call("batch_export", arguments("batch_export"))
                Issue.record("Unexpected confirmation")
            } catch let error as ToolFailure {
                #expect(error.message.contains("submitted and unconfirmed"))
            }
        }
        #expect(requests.count == 1)
    }
}

@Test func sceneEditsKeepFileAndProjectTimesAndRangeRequiresReadback() async throws {
    let start = 3600 + 1.0 / 24
    let end = start + 1001.0 / 30000
    let scene: Value = ["status": "ok", "count": 1, "applied": 1, "detectedCount": 3, "excludedCount": 2,
                        "sceneChanges": [["time": 10.5, "timelineTime": .double(start + 0.5)]]]
    let live: Value = ["status": "ok", "rangeStartSet": true, "rangeEndSet": true, "verified": true,
                       "startSeconds": .double(start), "endSeconds": .double(end)]
    var missing = live.fields
    missing.removeValue(forKey: "verified")
    let requests = try await recordedRequests(replies: [reply(1, scene), reply(2, live), reply(3, .object(missing))]) { bridge in
        let flow = EditingWorkflows(bridge: bridge)
        let output = try await flow.call("blade_scene_changes", arguments("blade_scene_changes"))
        #expect(try Value.string(output).decodedJSON() == scene)
        let args = try arguments("set_timeline_range", ["start_seconds": .double(start), "end_seconds": .double(end)])
        let range = try await flow.call("set_timeline_range", args)
        #expect(try Value.string(range).decodedJSON() == live)
        await #expect(throws: ToolFailure.self) { try await flow.call("set_timeline_range", args) }
    }
    #expect(requests.map { $0["method"].text } == ["scene.detect", "timeline.setRange", "timeline.setRange"])
}

@Test func generatedXMLPreservesProjectNamesAndClipRelativeMarkerTimes() throws {
    let items: Value = [["type": "gap", "duration": 3], ["type": "title", "duration": 5, "text": "A < B"],
                        ["type": "marker", "time": 5, "kind": "chapter", "name": "Act & Two"]]
    let args = try arguments("generate_fcpxml", ["project_name": "Act \"A\" & B", "items": .string(try items.json())])
    let xml = try XMLDocument(xmlString: TimelineXML.generate(args), options: [.nodeLoadExternalEntitiesNever])
    #expect(try xml.nodes(forXPath: "//project/@name").first?.stringValue == "Act \"A\" & B")
    #expect(try xml.nodes(forXPath: "//title/text/text-style").first?.stringValue == "A < B")
    #expect(try xml.nodes(forXPath: "//title/chapter-marker/@value").first?.stringValue == "Act & Two")
    #expect(try xml.nodes(forXPath: "//title/chapter-marker/@start").first?.stringValue == "8644800/2400s")
    #expect(try xml.nodes(forXPath: "//sequence/@duration").first?.stringValue == "19200/2400s")
}

@Test func fractionalFrameBoundariesMeetAndDissolvesOverlapTheEdit() throws {
    let items: Value = [["type": "gap", "duration": 0.15], ["type": "transition", "duration": 0.1],
                        ["type": "title", "duration": 0.15], ["type": "marker", "time": 0.2, "kind": "todo"]]
    let args = try arguments("generate_fcpxml", ["frame_rate": "29.97", "items": .string(try items.json())])
    let xml = try XMLDocument(xmlString: TimelineXML.generate(args), options: [.nodeLoadExternalEntitiesNever])
    #expect(try xml.nodes(forXPath: "//gap/@duration").first?.stringValue == "4004/30000s")
    #expect(try xml.nodes(forXPath: "//transition/@offset").first?.stringValue == "3003/30000s")
    #expect(try xml.nodes(forXPath: "//title/@offset").first?.stringValue == "4004/30000s")
    #expect(try xml.nodes(forXPath: "//title/@duration").first?.stringValue == "5005/30000s")
    #expect(try xml.nodes(forXPath: "//title/marker/@start").first?.stringValue == "108002002/30000s")
    #expect(try xml.nodes(forXPath: "//sequence/@duration").first?.stringValue == "9009/30000s")
}

@Test func invalidItemsDoNotGenerateAReplacementTimeline() throws {
    for items in [#"[{"type":"unknown"}]"#, #"[{"duration":-0.001}]"#, #"[{"type":"transition"}]"#] {
        let args = try arguments("generate_fcpxml", ["items": .string(items)])
        #expect(throws: ToolFailure.self) { try TimelineXML.generate(args) }
    }
}

@Test func subtitlesKeepMultilineTextAndFractionalSeconds() {
    let markers = TimelineXML.subtitleMarkers("1\r\n00:00:01,125 --> 00:00:03,000\r\nWord\r\nwrap\r\n\r\ninvalid")
    #expect(markers == [["time": 1.125, "kind": "standard", "name": "Word wrap"]])
}

@Test func bridgeMatchesReplyIDsAndKeepsConnectionAfterRPCError() async throws {
    let replies: [Value] = [
        ["method": "events.notification", "params": [:]], reply(98, ["stale": true]),
        ["jsonrpc": "2.0", "id": 1, "error": ["message": "Detailed state unavailable"]],
        reply(2, ["itemCount": 4, "selectedCount": 1, "sequenceName": "Test",
                  "playheadTime": ["seconds": 2.5]])
    ]
    let requests = try await recordedRequests(replies: replies) { bridge in
        let text = try await EditingWorkflows(bridge: bridge).call("verify_action", arguments("verify_action"))
        let result = try Value.string(text).decodedJSON()
        #expect(result["item_count"] == 4)
        #expect(result["playhead_seconds"] == 2.5)
    }
    #expect(requests.map { $0["method"].text } == ["timeline.getDetailedState", "timeline.getState"])
    #expect(requests.map { $0["id"].intValue } == [1, 2])
}

@Test func lostReplyDoesNotReplayAnEditingRequest() async throws {
    let requests = try await recordedRequests(replies: []) { bridge in
        await #expect(throws: ToolFailure.self) { try await bridge.call(BridgeRequest("timeline.action", ["action": "blade"])) }
    }
    #expect(requests.count == 1)
}

@Test func failedFileImportIsAnErrorEvenWithoutAnErrorField() async throws {
    let requests = try await recordedRequests(replies: [reply(1, ["status": "failed", "message": "Failed to open file"])]) { bridge in
        do {
            _ = try await bridge.call(BridgeRequest("fcpxml.import"))
            Issue.record("A failed import was reported as successful")
        } catch let failure as ToolFailure {
            // An import failure returns the whole receipt so callers can inspect it.
            let receipt = try Value.string(failure.message).decodedJSON()
            #expect(receipt == ["status": "failed", "message": "Failed to open file"])
        }
    }
    #expect(requests.count == 1)
}

private let importReady: Value = ["capabilities": ["fcpxmlImportAcknowledgement": true, "fcpxmlProjectReceiptVerified": true,
                                                   "fcpxmlImportDestinationVerified": true,
                                                   "fcpxmlImportDestinationCapture": true]]
private let capturedEvent: Value = ["status": "ok", "destinationToken": "Event-A"]
private let importedProject: Value = ["status": "imported", "importOK": true, "importKind": "project", "verifiedProjectCount": 1,
                                      "destinationToken": "Event-A"]
private let projectXML: Value = "<fcpxml><project><sequence><spine/></sequence></project></fcpxml>"

@Test func internalProjectImportsProbeCapabilitiesAndValidateReceipts() async throws {
    let name = "import_fcpxml"
    let args = try arguments(name, ["xml": projectXML, "internal": true])
    for flag: Value in [.null, false, "true", 1] {
        let version: Value = flag.isNull ? [:] : ["capabilities": ["fcpxmlImportAcknowledgement": flag]]
        let requests = try await recordedRequests(replies: [reply(1, version)]) { bridge in
            await #expect(throws: ToolFailure.self) { try await EditingWorkflows(bridge: bridge).call(name, args) }
        }
        #expect(requests.map { $0["method"].text } == ["system.version"])
    }
    for invalid: Value in [["importOK": true, "status": "accepted", "importKind": "clips"],
                           ["importOK": 1, "status": "imported", "importKind": "project"],
                           ["importOK": true, "status": "ok", "importKind": "project"], ["error": "Rejected"]] {
        let requests = try await recordedRequests(replies: [reply(1, importReady), reply(2, invalid)]) { bridge in
            await #expect(throws: ToolFailure.self) { try await EditingWorkflows(bridge: bridge).call(name, args) }
        }
        #expect(requests.map { $0["method"].text } == ["system.version", "fcpxml.import"])
    }
    let accepted: Value = ["status": "accepted", "importKind": "clips", "importOK": true]
    let requests = try await recordedRequests(replies: [reply(1, accepted)]) { bridge in
        let clips = try arguments(name, ["xml": "<fcpxml><event><asset-clip/></event></fcpxml>"])
        let response = try await EditingWorkflows(bridge: bridge).call(name, clips)
        #expect(try Value.string(response).decodedJSON() == accepted)
    }
    #expect(requests.count == 1)
    #expect(requests.first?["params"]["requireProject"] == false)
}

@Test func cancelledOrIncompleteProjectReceiptsStopTheCollectionWithoutReplay() async throws {
    let documents: Value = [["xml": projectXML], ["xml": projectXML], ["xml": projectXML]]
    let accepted: Value = ["status": "accepted", "importOK": true, "importKind": "project", "destinationToken": "Event-A"]
    let failures: [[String: Value]] = [
        ["parseOK": false], ["destinationToken": "event-a"], ["destinationToken": ""],
        ["status": "imported", "verifiedProjectCount": 1, "imported": false],
        ["status": "cancelled"], ["status": "failed"], ["accepted": false], ["success": false], ["cancelled": true],
        ["status": "imported"], ["status": "imported", "verifiedProjectCount": true],
        ["status": "imported", "verifiedProjectCount": 2], ["uncertain": true], ["error": "lost reply"]
    ]
    for changes in failures {
        let invalid = accepted.fields.merging(changes) { _, new in new }
        let replies = [reply(1, importReady), reply(2, importedProject), reply(3, importReady), reply(4, .object(invalid))]
        let requests = try await recordedRequests(replies: replies) { bridge in
            do {
                _ = try await TimelineExchange(bridge: bridge).importDocuments(documents, format: "aaf", destinationToken: "Event-A")
                Issue.record("Unexpected import success")
            } catch let failure as ToolFailure {
                let report = try Value.string(failure.message).decodedJSON()
                #expect(report["status"] == "partial")
                #expect(report["timelines_imported"] == 1 && report["timelines_accepted"] == 0)
                #expect(report["skippedIndices"] == [2])
                #expect(report["details"].list.first?["destinationToken"] == "Event-A")
            }
        }
        #expect(requests.count == 4)
        #expect(requests.last?["params"]["expectedDestinationToken"] == "Event-A")
    }
    let legacy: Value = ["capabilities": ["fcpxmlImportAcknowledgement": true]]
    let requests = try await recordedRequests(replies: [reply(1, legacy), reply(2, accepted)]) { bridge in
        let flow = EditingWorkflows(bridge: bridge)
        let name = "import_fcpxml"
        await #expect(throws: ToolFailure.self) { try await flow.call(name, arguments(name, ["xml": projectXML])) }
        let result = try await flow.call(name, arguments(name, ["xml": projectXML, "internal": false]))
        #expect(try Value.string(result).decodedJSON() == accepted)
    }
    #expect(requests.map { $0["method"].text } == ["system.version", "fcpxml.import"])
}

@Test func collectionBindsTheFirstDestinationAndRetainsThePrefixOnCancellation() async throws {
    let docs: Value = [["xml": projectXML], ["xml": projectXML]]
    let accepted: Value = ["importOK": true, "importKind": "project", "status": "accepted",
                           "destinationToken": "Event-A", "imported": false]
    let replies = [reply(1, importReady), reply(2, accepted), reply(3, importReady), reply(4, importedProject)]
    let completed = try await recordedRequests(replies: replies) { bridge in
        let text = try await TimelineExchange(bridge: bridge).importDocuments(docs, format: "aaf", destinationToken: "Event-A")
        let report = try Value.string(text).decodedJSON()
        #expect(report["timelines_imported"] == 1 && report["timelines_accepted"] == 1)
    }
    #expect(completed.count == 4)
    #expect(completed[1]["params"]["expectedDestinationToken"] == "Event-A")
    #expect(completed[3]["params"]["expectedDestinationToken"] == "Event-A")
    #expect(completed[1]["params"]["allowFileFallback"] == false && completed[3]["params"]["allowFileFallback"] == false)
    let cancelled = try await recordedRequests(replies: Array(replies.prefix(2))) { bridge in
        do {
            _ = try await TimelineExchange(bridge: bridge).importDocuments(docs, format: "aaf", destinationToken: "Event-A") { index in
                if index == 1 { throw CancellationError() }
            }
            Issue.record("Cancellation reported success")
        } catch let failure as ToolFailure {
            let report = try Value.string(failure.message).decodedJSON()
            #expect(report["status"] == "partial" && report["timelines_accepted"] == 1)
            #expect(report["details"].list.first?["destinationToken"] == "Event-A")
            #expect(report["details"].list.last?["cancelled"] == true)
        }
    }
    #expect(cancelled.count == 2)
    let veto: Value = ["jsonrpc": "2.0", "id": 4, "error": ["code": -1, "message": "Parse veto",
                                                             "data": ["parseOK": false, "importOK": false]]]
    let rejected = try await recordedRequests(replies: Array(replies.prefix(3)) + [veto]) { bridge in
        do {
            _ = try await TimelineExchange(bridge: bridge).importDocuments(docs, format: "aaf", destinationToken: "Event-A")
            Issue.record("Parse failure reported success")
        } catch let failure as ToolFailure {
            let report = try Value.string(failure.message).decodedJSON()
            #expect(report["status"] == "partial" && report["timelines_accepted"] == 1)
            let detail = try #require(report["details"].list.last?["error"].stringValue)
            #expect(detail.contains("Parse veto") && detail.contains("parseOK"))
        }
    }
    #expect(rejected.count == 4)
    let old: Value = ["capabilities": ["fcpxmlImportAcknowledgement": true, "fcpxmlProjectReceiptVerified": true]]
    let legacy = try await recordedRequests(replies: [reply(1, old), reply(2, old), reply(3, importedProject)]) { bridge in
        let flow = TimelineExchange(bridge: bridge)
        await #expect(throws: ToolFailure.self) { try await flow.importDocuments(docs, format: "aaf", destinationToken: "Event-A") }
        let args = try arguments("import_fcpxml", ["xml": projectXML, "internal": true])
        let text = try await flow.run("import_fcpxml", args)
        let report = try Value.string(text).decodedJSON()
        #expect(report["status"] == "accepted" && report["imported"] == false)
        #expect(report["verifiedProjectCount"].isNull)
    }
    #expect(legacy.map { $0["method"].text } == ["system.version", "system.version", "fcpxml.import"])
}

@Test func adapterOutputRequiresAnIndependentImportProbe() async throws {
    let documents: Value = [["xml": projectXML]]
    for flag: Value in [.null, false, 1, "true"] {
        let version: Value = flag.isNull ? [:] : ["capabilities": ["fcpxmlImportAcknowledgement": flag]]
        let requests = try await recordedRequests(replies: [reply(1, version)]) { bridge in
            await #expect(throws: ToolFailure.self) {
                try await TimelineExchange(bridge: bridge).importDocuments(documents, format: "edl", destinationToken: "Event-A")
            }
        }
        #expect(requests.map { $0["method"].text } == ["system.version"])
    }
    let accepted: Value = ["importOK": true, "importKind": "project", "status": "accepted", "destinationToken": "Event-A"]
    let requests = try await recordedRequests(replies: [reply(1, importReady), reply(2, accepted)]) { bridge in
        let result = try await TimelineExchange(bridge: bridge).importDocuments(documents, format: "edl", destinationToken: "Event-A")
        let report = try Value.string(result).decodedJSON()
        #expect(report["timelines_imported"] == 0 && report["timelines_accepted"] == 1)
    }
    #expect(requests.map { $0["method"].text } == ["system.version", "fcpxml.import"])
    #expect(requests.last?["params"]["requireProject"] == true)
}

@Test func importBindsTheEventBeforeConversionAndStopsOnEitherSwitch() async throws {
    let args = try arguments("import_otio", ["path": "Cut.aaf"])
    let refusal: Value = ["status": "error", "importOK": false, "error": "Event changed before submission"]
    let documents: Value = [["xml": projectXML], ["xml": projectXML]]
    let accepted: Value = ["status": "accepted", "importOK": true, "importKind": "project",
                           "destinationToken": "Event-A", "imported": false]
    for (completed, handoff) in [(0, false), (1, false), (1, true), (2, false)] {
        let first = handoff ? accepted : importedProject
        var replies = [reply(1, importReady), reply(2, capturedEvent), reply(3, ["documents": documents]),
                       reply(4, importReady), reply(5, completed == 0 ? refusal : first)]
        if completed > 0 {
            replies += [reply(6, importReady), reply(7, completed == 1 ? refusal : importedProject)]
        }
        let requests = try await recordedRequests(replies: replies) { bridge in
            let flow = TimelineExchange(bridge: bridge)
            let report: Value
            do {
                let text = try await flow.run("import_otio", args, importAdapter: { request in
                    #expect(request["operation"] == "import")
                    // Record conversion between capture and the first guarded
                    // submission on this fixture's local socket.
                    let value = try await bridge.call(BridgeRequest("fixture.convert"))
                    return value["documents"]
                })
                #expect(completed == 2)
                report = try Value.string(text).decodedJSON()
            } catch let failure as ToolFailure {
                #expect(completed < 2)
                report = try Value.string(failure.message).decodedJSON()
                #expect(report["failedIndex"] == .int(completed))
                let skipped: Value = completed == 0 ? [1] : []
                #expect(report["skippedIndices"] == skipped)
                #expect(failure.message.contains("Event changed"))
            }
            #expect(report["timelines_imported"] == .int(handoff ? 0 : completed))
            #expect(report["timelines_accepted"] == .int(handoff ? 1 : 0))
            #expect(report["status"].text == ["error", "partial", "imported"][completed])
            if completed > 0 {
                #expect(report["details"].list.first?["destinationToken"] == "Event-A")
                #expect(report["details"].list.first?["status"] == first["status"])
            }
        }
        let methods = requests.map { $0["method"].text }
        #expect(Array(methods.prefix(3)) == ["system.version", "fcpxml.captureImportDestination", "fixture.convert"])
        #expect(requests[1]["params"].fields.isEmpty)
        #expect(requests.count == replies.count)
        let submissions = requests.filter { $0["method"] == "fcpxml.import" }
        #expect(submissions.count == min(completed + 1, 2))
        for call in submissions {
            #expect(call["params"]["expectedDestinationToken"] == "Event-A")
            #expect(call["params"]["allowFileFallback"] == false && call["params"]["requireProject"] == true)
        }
    }
}

@Test func importRefusesLegacyOrMissingCaptureAndRetargetedFirstReceipt() async throws {
    let args = try arguments("import_otio", ["path": "Cut.edl"])
    for flag: Value in [.null, false, "true", 1] {
        var caps = importReady["capabilities"].fields
        caps["fcpxmlImportDestinationCapture"] = flag.isNull ? nil : flag
        let requests = try await recordedRequests(replies: [reply(1, ["capabilities": .object(caps)])]) { bridge in
            await #expect(throws: ToolFailure.self) {
                try await TimelineExchange(bridge: bridge).run("import_otio", args, importAdapter: { _ in
                    Issue.record("Converted before capture")
                    return []
                })
            }
        }
        #expect(requests.map { $0["method"].text } == ["system.version"])
    }
    for bad: Value in [[:], ["status": "ok"], ["status": "ok", "destinationToken": " "],
                       ["status": "ok", "uncertain": true, "destinationToken": "Event-A"], ["error": "No event"]] {
        let requests = try await recordedRequests(replies: [reply(1, importReady), reply(2, bad)]) { bridge in
            await #expect(throws: ToolFailure.self) {
                try await TimelineExchange(bridge: bridge).run("import_otio", args, importAdapter: { _ in
                    Issue.record("Converted with a rejected capture")
                    return []
                })
            }
        }
        #expect(requests.count == 2)
    }
    for status: Value in ["accepted", "imported"] {
        var other: [String: Value] = ["status": status, "importKind": "project", "importOK": true, "destinationToken": "Event-B"]
        if status == "imported" { other["verifiedProjectCount"] = 1 }
        let replies = [reply(1, importReady), reply(2, capturedEvent), reply(3, importReady), reply(4, .object(other))]
        let requests = try await recordedRequests(replies: replies) { bridge in
            await #expect(throws: ToolFailure.self) {
                try await TimelineExchange(bridge: bridge).run("import_otio", args, importAdapter: { _ in [["xml": projectXML]] })
            }
        }
        #expect(requests.count == 4)
        #expect(requests.last?["params"]["expectedDestinationToken"] == "Event-A")
    }
}

@Test func nativeConversionRequiresV4AndNeverReplaysAnAmbiguousImport() async throws {
    let flags: Value = ["capabilities": ["otioTimelineConversionV4": true]]
    let converted: Value = ["status": "ok", "fcpxml": projectXML]
    for result: Value in [["status": "accepted", "importOK": true, "importKind": "project", "destinationToken": "Event-A"],
                          ["error": "lost reply"]] {
        let replies = [reply(1, importReady), reply(2, capturedEvent), reply(3, flags), reply(4, converted),
                       reply(5, importReady), reply(6, result)]
        let requests = try await recordedRequests(replies: replies) { bridge in
            let args = try arguments("import_otio", ["otio_json": "{}"])
            let exchange = TimelineExchange(bridge: bridge)
            if result["status"] == "accepted" {
                let report = try await exchange.run("import_otio", args)
                let value = try Value.string(report).decodedJSON()
                #expect(value["timelines_imported"] == 0 && value["timelines_accepted"] == 1)
            } else {
                await #expect(throws: ToolFailure.self) { try await exchange.run("import_otio", args) }
            }
        }
        #expect(requests.map { $0["method"].text } == ["system.version", "fcpxml.captureImportDestination",
                                                       "system.version", "otio.toFCPXML", "system.version", "fcpxml.import"])
        #expect(requests.last?["params"]["expectedDestinationToken"] == "Event-A")
        #expect(requests.last?["params"]["allowFileFallback"] == false)
    }
}

@Test func nativeRefusalCannotSendMarkedGeneratorsToALossyAdapter() async throws {
    let generator: Value = ["OTIO_SCHEMA": "GeneratorReference.1", "generator_kind": "color"]
    let title: Value = ["OTIO_SCHEMA": "GeneratorReference.1", "generator_kind": "fcpx.title"]
    let text: Value = ["OTIO_SCHEMA": "GeneratorReference.1", "parameters": ["text_xml": ["<text/>"]]]
    let empty: Value = ["OTIO_SCHEMA": "GeneratorReference.1", "parameters": ["text_xml": []]]
    let cases = [(true, generator, true, false), (false, generator, true, false), (false, empty, true, false),
                 (true, title, true, true), (false, text, true, true), (false, generator, false, true)]
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".otio")
    defer { try? FileManager.default.removeItem(at: file) }
    for (legacy, ref, marked, allowed) in cases {
        let markers: Value = marked ? [["name": "Keep"]] : []
        let clip: Value = legacy
            ? ["OTIO_SCHEMA": "Clip.1", "media_reference": ref, "markers": markers]
            : ["OTIO_SCHEMA": "Clip.2", "active_media_reference_key": "chosen", "markers": markers,
               "media_references": ["DEFAULT_MEDIA": title, "chosen": ref]]
        let track: Value = ["children": [["OTIO_SCHEMA": "Clip.2"], clip]]
        let tree: Value = ["children": [["tracks": ["children": [track]]]]]
        let json = try tree.json()
        try json.write(to: file, atomically: true, encoding: .utf8)
        let args = try arguments("import_otio", legacy ? ["otio_json": .string(json)] : ["path": .string(file.path)])
        var replies = [reply(1, importReady), reply(2, capturedEvent),
                       reply(3, ["capabilities": ["otioTimelineConversionV4": true]]),
                       reply(4, ["error": "unsupported timeline"])]
        if allowed { replies += [reply(5, importReady), reply(6, importedProject)] }
        let requests = try await recordedRequests(replies: replies) { bridge in
            do {
                let result = try await TimelineExchange(bridge: bridge).run("import_otio", args, importAdapter: { input in
                    #expect(allowed)
                    #expect(input["path"] == "" && input["otio_json"] == .string(json))
                    return [["xml": projectXML]]
                })
                #expect(allowed)
                #expect(try Value.string(result).decodedJSON()["status"] == "imported")
            } catch let failure as ToolFailure {
                #expect(!allowed && failure.message.contains("marker on a non-title generator"))
            }
        }
        #expect(requests.filter { $0["method"] == "otio.toFCPXML" }.count == 1)
        let submissions = requests.filter { $0["method"] == "fcpxml.import" }
        #expect(submissions.count == (allowed ? 1 : 0))
        if allowed { #expect(submissions.first?["params"]["expectedDestinationToken"] == "Event-A") }
    }
}

@Test func fcpxmlPackageImportsAllProjectsWithoutAnAdapter() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".fcpxmld")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let xml = """
    <fcpxml version="1.14"><library><event name="Test">
      <project name="First"><sequence duration="100/25s"><spine>
        <clip><video ref="r1"/><title lane="1"/></clip>
      </spine></sequence></project>
      <project name="Second"><sequence duration="8s"><spine/></sequence></project>
    </event></library></fcpxml>
    """
    try Data(xml.utf8).write(to: directory.appendingPathComponent("Info.fcpxml"))
    var receipt = importedProject.fields
    receipt["verifiedProjectCount"] = 2
    let replies = [reply(1, importReady), reply(2, capturedEvent), reply(3, importReady), reply(4, .object(receipt))]
    let requests = try await recordedRequests(replies: replies) { bridge in
        let args = try arguments("import_otio", ["path": .string(directory.path)])
        let text = try await TimelineExchange(bridge: bridge).run("import_otio", args)
        let imported = try Value.string(text).decodedJSON()
        #expect(imported["timelines_total"] == 2)
        #expect(imported["details"].list.map { $0["duration_seconds"].number } == [4, 8])
        #expect(imported["details"].list.first?["clips"] == 2)
        #expect(imported["details"].list.first?["tracks"] == 2)
    }
    #expect(requests.map { $0["method"].text } == ["system.version", "fcpxml.captureImportDestination",
                                                   "system.version", "fcpxml.import"])
    #expect(requests.last?["params"]["expectedDestinationToken"] == "Event-A")
    #expect(requests.last?["params"]["requireProject"] == true)
    #expect(requests.last?["params"]["xml"].stringValue == xml)
    let browserXML = "<fcpxml><event><asset-clip/></event></fcpxml>"
    try Data(browserXML.utf8).write(to: directory.appendingPathComponent("Info.fcpxml"))
    let accepted: Value = ["status": "accepted", "importKind": "clips", "importOK": true, "destinationToken": "Event-A"]
    let browser = try await recordedRequests(replies: Array(replies.prefix(3)) + [reply(4, accepted)]) { bridge in
        let args = try arguments("import_otio", ["path": .string(directory.path)])
        let text = try await TimelineExchange(bridge: bridge).run("import_otio", args)
        #expect(try Value.string(text).decodedJSON()["status"] == "accepted")
    }
    #expect(browser.last?["params"]["expectedDestinationToken"] == "Event-A")
    #expect(browser.last?["params"]["requireProject"] == false)
    #expect(browser.last?["params"]["allowFileFallback"] == false)
}

@Test func partialAdapterImportReportsBothProjectsWithoutRetrying() async throws {
    let documents: Value = [["summary": ["name": "First"], "xml": projectXML],
                            ["summary": ["name": "Second"], "error": "Conversion failed"]]
    let requests = try await recordedRequests(replies: [reply(1, importReady), reply(2, importedProject)]) { bridge in
        let exchange = TimelineExchange(bridge: bridge)
        await #expect(throws: ToolFailure.self) { try await exchange.importDocuments([], format: "otio", destinationToken: "Event-A") }
        await #expect(throws: ToolFailure.self) {
            try await exchange.importDocuments([["xml": "<fcpxml><clip/></fcpxml>"]], format: "edl", destinationToken: "Event-A")
        }
        do {
            _ = try await exchange.importDocuments(documents, format: "otio", destinationToken: "Event-A")
            Issue.record("A partial import was reported as successful")
        } catch let failure as ToolFailure {
            let report = try Value.string(failure.message).decodedJSON()
            #expect(report["status"] == "partial")
            #expect(report["timelines_imported"] == 1)
            #expect(report["details"].list.last?["name"] == "Second")
        }
    }
    #expect(requests.map { $0["method"].text } == ["system.version", "fcpxml.import"])
}

@Test func convertedExportRefusesAnExistingEditBeforeCapturingXML() async throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: folder) }
    let original = Data("edit".utf8)
    for ext in ["otio", "edl", "aaf", "otioz"] {
        let target = folder.appendingPathComponent("Edit." + ext)
        try original.write(to: target)
        let exchange = TimelineExchange(bridge: Bridge())
        let before = try exchange.destinationStamp(target)
        let requests = try await recordedRequests(replies: []) { bridge in
            let flow = EditingWorkflows(bridge: bridge)
            let flags: [Value] = ext == "otioz" ? [.null, false, true] : [.null, false]
            for flag in flags {
                var input: [String: Value] = ["path": .string(target.path)]
                if !flag.isNull { input["replace_existing"] = flag }
                let args = try arguments("export_otio", input)
                await #expect(throws: ToolFailure.self) { try await flow.call("export_otio", args) }
            }
        }
        #expect(requests.isEmpty)
        #expect(try Data(contentsOf: target) == original)
        #expect(try exchange.destinationStamp(target) == before)
    }
}

// Model the exchange syscall alone on filesystems without RENAME_SWAP.
private func modelExchange(_ staged: URL, _ target: URL) throws -> Int32 {
    let holding = staged.deletingLastPathComponent().appendingPathComponent(".held")
    let files = FileManager.default
    try files.moveItem(at: staged, to: holding)
    try files.moveItem(at: target, to: staged)
    try files.moveItem(at: holding, to: target)
    return 0
}

@Test func convertedReplacementChecksBothEntriesAfterTheLastComparison() async throws {
    let strict = ProcessInfo.processInfo.environment["SPLICEKIT_REQUIRE_REAL_EXCHANGE"] == "1"
    try await replacementScenarios(["native", "native race"], strict: strict)
}

@Test func convertedReplacementModelsConflictsUnsupportedVolumesAndOpenWriters() async throws {
    try await replacementScenarios(["new inode", "in place", "later save", "unsupported", "open writer", "unconfirmed"],
                                   strict: false)
}

private func exchangeDirectory(_ url: URL) throws -> Value {
    let info = try #require(try TimelineExchange.readFileInfo(url))
    try #require(info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR))
    try #require(url.path == url.resolvingSymlinksInPath().path)
    let inode = try #require(Int(exactly: info.st_ino))
    return ["path": .string(url.path), "device": .int(Int(info.st_dev)), "inode": .int(inode)]
}

private func replacementScenarios(_ scenarios: [String], strict: Bool) async throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.resolvingSymlinksInPath()
    let approved = try exchangeDirectory(root)
    if strict {
        let env = ProcessInfo.processInfo.environment
        try #require(env["SPLICEKIT_EXCHANGE_ROOT"] == root.path)
        try #require(Int(env["SPLICEKIT_EXCHANGE_DEVICE"] ?? "") == approved["device"].intValue)
        try #require(Int(env["SPLICEKIT_EXCHANGE_INODE"] ?? "") == approved["inode"].intValue)
    }
    let folder = root.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: folder) }
    let directory = try exchangeDirectory(folder)
    try #require(directory["device"] == approved["device"])
    try #require(folder.deletingLastPathComponent().path == root.path)
    let exchange = TimelineExchange(bridge: Bridge())
    let old = Data("old".utf8), saved = Data("new".utf8), output = Data("converted".utf8)
    for scenario in scenarios {
        let race = scenario == "native race"
        let label = race ? "competitor" : "approved"
        let target = folder.appendingPathComponent((strict ? label : "Cut") + ".otio")
        try #require(try exchangeDirectory(root) == approved)
        try #require(try exchangeDirectory(folder) == directory)
        try old.write(to: target)
        let original = try #require(try exchange.destinationStamp(target))
        let writer = try FileHandle(forWritingTo: target)
        defer { try? writer.close() }
        var displaced: Value?
        var candidate: Value?
        var sidecar: URL?
        var attempts = 0
        var code: Int32 = 0
        let result: Value
        do {
            result = try await exchange.exportConverted(to: target, replace: true, rate: 0, capture: {
                try Data(exportedXML.utf8).write(to: $0)
            }, adapter: { fields in
                // The adapter receives a dictionary. Read it as a Value.
                let params = Value.object(fields)
                try output.write(to: URL(fileURLWithPath: params["path"].text))
                return ["status": "ok", "path": params["path"], "bytes": .int(output.count)]
            }, exchangeFiles: { stage, destination in
                attempts += 1
                #expect(try exchange.destinationStamp(destination) == original)
                candidate = try exchange.destinationStamp(stage)
                if scenario == "new inode" || scenario == "native race" { try saved.write(to: destination, options: .atomic) }
                if scenario == "in place" {
                    try writer.write(contentsOf: saved)
                    try writer.synchronize()
                }
                displaced = try exchange.destinationStamp(destination)
                switch scenario {
                case "native", "native race": code = TimelineExchange.exchangeFiles(stage, destination)
                case "unsupported":
                    let extra = stage.deletingLastPathComponent().appendingPathComponent("keep")
                    try saved.write(to: extra)
                    sidecar = extra
                    code = ENOTSUP
                default: code = try modelExchange(stage, destination)
                }
                if scenario == "later save" { try saved.write(to: destination, options: .atomic) }
                return scenario == "unconfirmed" ? EIO : code
            })
            #expect(scenario == "open writer" || scenario == "native")
            #expect(result["fileExchangeVerified"] == true)
        } catch let failure as ToolFailure {
            if code != 0 {
                try #require(!strict, "The focused exchange requires native RENAME_SWAP")
                #expect(scenario == "unsupported" || scenario.hasPrefix("native"))
                #expect([ENOTSUP, EOPNOTSUPP, ENOSYS, EINVAL].contains(code))
                #expect(failure.message.contains("fresh filename"))
                #expect(attempts == 1)
                #expect(try exchange.destinationStamp(target) == displaced)
                #expect(try Data(contentsOf: target) == (scenario == "native race" ? saved : old))
                if scenario == "unsupported" {
                    let extra = try #require(sidecar)
                    #expect(try Data(contentsOf: extra) == saved)
                }
                continue
            }
            #expect(["new inode", "in place", "later save", "native race", "unconfirmed"].contains(scenario))
            result = try Value.string(failure.message).decodedJSON()
            #expect(result["status"] == "error" && result["uncertain"] == true)
            #expect(result["fileExchangeVerified"] == false)
        }
        #expect(attempts == 1)
        #expect(result["path"].text == target.path)
        let recovery = URL(fileURLWithPath: try #require(result["recoveryPath"].stringValue))
        let previous = try #require(try exchange.destinationStamp(recovery))
        #expect(previous["inode"] == displaced?["inode"])
        #expect(previous["sha256"] == displaced?["sha256"])
        if scenario == "open writer" {
            try writer.write(contentsOf: saved)
            try writer.synchronize()
        }
        let expected = ["later save", "native", "unconfirmed"].contains(scenario) ? old : saved
        #expect(try Data(contentsOf: recovery) == expected)
        #expect(try Data(contentsOf: target) == (scenario == "later save" ? saved : output))
        #expect(try files.contentsOfDirectory(atPath: recovery.deletingLastPathComponent().path) == [target.lastPathComponent])
        if strict {
            try #require(scenario == "native" || race)
            try #require(code == 0 && attempts == 1)
            try #require(try exchangeDirectory(root) == approved)
            try #require(try exchangeDirectory(folder) == directory)
            try #require(recovery.deletingLastPathComponent().deletingLastPathComponent().path == folder.path)
            let moved = try #require(displaced)
            let staged = try #require(candidate)
            let delivered = try #require(try exchange.destinationStamp(target))
            try #require((moved["inode"] != original["inode"]) == race)
            try #require(result["fileExchangeVerified"] == .bool(!race))
            try #require((result.fields["uncertain"] ?? false) == .bool(race))
            try #require(result["status"].text == (race ? "error" : "ok"))
            try #require(try Data(contentsOf: recovery) == expected)
            try #require(try Data(contentsOf: target) == output)
            for key in ["device", "inode", "sha256"] {
                try #require(previous[key] == moved[key])
                try #require(delivered[key] == staged[key])
            }
            func record(_ url: URL, _ stamp: Value) throws -> Value {
                try #require(url.resolvingSymlinksInPath().path == url.path)
                try #require(stamp["device"] == approved["device"])
                return ["path": .string(url.path), "device": stamp["device"], "inode": stamp["inode"], "sha256": stamp["sha256"]]
            }
            let evidence: Value = ["client": "swift", "scenario": .string(label), "nativeResult": .int(Int(code)),
                                   "root": approved, "directory": directory, "output": try record(target, delivered),
                                   "recovery": try record(recovery, previous), "displaced": try record(target, moved),
                                   "fileExchangeVerified": result["fileExchangeVerified"], "uncertain": .bool(race)]
            print("SPLICEKIT_EXCHANGE " + String(decoding: try JSONEncoder().encode(evidence), as: UTF8.self))
        }
    }
}

@Test func convertedExportContainsLegacyWritersAndProtectsLateDestinations() async throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: folder) }
    let exchange = TimelineExchange(bridge: Bridge())
    let target = folder.appendingPathComponent("Été 京都.otio")
    let original = Data("old".utf8), late = Data("new".utf8), output = Data("converted".utf8)
    var winner: Value?
    func convertEdit(_ scenario: String, replace: Bool) async throws -> Value {
        try await exchange.exportConverted(to: target, replace: replace, rate: 24, capture: { source in
            try Data(exportedXML.utf8).write(to: source)
            if scenario == "capture" {
                try late.write(to: target)
                winner = try exchange.destinationStamp(target)
            }
        }, adapter: { fields in
            // The adapter receives a dictionary. Read it as a Value.
            let request = Value.object(fields)
            #expect(request["operation"] == "export")
            #expect(request["replaceExisting"] == false)
            #expect(request["rate"] == 24)
            let source = URL(fileURLWithPath: request["source"].text)
            #expect(try Data(contentsOf: source) == Data(exportedXML.utf8))
            let staged = URL(fileURLWithPath: request["path"].text)
            #expect(staged != target)
            #expect(!files.fileExists(atPath: staged.path))
            // Simulate a legacy executable that always overwrites the supplied path.
            try output.write(to: staged)
            if scenario == "conversion" {
                try late.write(to: target, options: .atomic)
                winner = try exchange.destinationStamp(target)
            }
            return ["status": "ok", "path": request["path"], "bytes": .int(scenario == "bad size" ? 1 : output.count)]
        }, exchangeFiles: modelExchange)
    }
    for scenario in ["capture", "conversion"] {
        for replace in [false, true] {
            await #expect(throws: ToolFailure.self) { try await convertEdit(scenario, replace: replace) }
            #expect(try Data(contentsOf: target) == late)
            #expect(try exchange.destinationStamp(target) == winner)
            try files.removeItem(at: target)
        }
    }
    let created = try await convertEdit("new", replace: false)
    #expect(created["path"].text == target.path)
    #expect(try Data(contentsOf: target) == output)
    try original.write(to: target)
    await #expect(throws: ToolFailure.self) { try await convertEdit("bad size", replace: true) }
    #expect(try Data(contentsOf: target) == original)
    await #expect(throws: ToolFailure.self) { try await convertEdit("conversion", replace: true) }
    #expect(try Data(contentsOf: target) == late)
    #expect(try exchange.destinationStamp(target) == winner)
    let replaced = try await convertEdit("replace", replace: true)
    #expect(replaced["path"].text == target.path)
    #expect(try Data(contentsOf: target) == output)
    #expect(replaced["fileExchangeVerified"] == true)
    let recovery = URL(fileURLWithPath: try #require(replaced["recoveryPath"].stringValue))
    #expect(try Data(contentsOf: recovery) == late)
    #expect(try files.contentsOfDirectory(atPath: folder.path).count == 2)
}

@Test func freshConvertedFilesHandleUnsupportedLinksWithoutReplacingACompetingSave() async throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: folder) }
    let fresh = Data("fresh".utf8), winner = Data("winner".utf8)
    for ext in ["otio", "edl", "aaf"] {
        for code in [ENOTSUP, EPERM] {
            for scenario in ["save", "race", "neither", "link conflict"] {
                let target = folder.appendingPathComponent("Cut." + ext)
                let flow = TimelineExchange(bridge: Bridge(), linkFile: { _, destination in
                    if scenario == "link conflict" {
                        try winner.write(to: destination, options: .withoutOverwriting)
                        return EEXIST
                    }
                    return code
                }, moveExclusive: { stage, destination in
                    #expect(scenario != "link conflict")
                    if scenario == "neither" { return ENOTSUP }
                    if scenario == "race" { try winner.write(to: destination, options: .withoutOverwriting) }
                    guard renamex_np(stage.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { return errno }
                    try winner.write(to: stage, options: .withoutOverwriting)
                    return 0
                })
                var priorStage: URL?
                do {
                    let result = try await flow.exportConverted(to: target, replace: true, rate: 0, capture: {
                        try Data(exportedXML.utf8).write(to: $0)
                    }, adapter: { fields in
                        // The adapter receives a dictionary. Read it as a Value.
                        let input = Value.object(fields)
                        let stage = URL(fileURLWithPath: input["path"].text)
                        priorStage = stage
                        try fresh.write(to: stage)
                        return ["status": "ok", "path": input["path"], "bytes": .int(fresh.count)]
                    })
                    #expect(scenario == "save")
                    #expect(result["path"].text == target.path)
                    #expect(try Data(contentsOf: target) == fresh)
                    let stage = try #require(priorStage)
                    #expect(try Data(contentsOf: stage) == winner)
                } catch let failure as ToolFailure {
                    if scenario == "neither" {
                        #expect(failure.message.contains("another volume"))
                        #expect(!files.fileExists(atPath: target.path))
                        continue
                    }
                    #expect(scenario == "race" || scenario == "link conflict")
                    #expect(try Data(contentsOf: target) == winner)
                }
                try files.removeItem(at: target)
            }
        }
    }
}

@Test func freshPublicationsVerifyDeliveredBytesAndIdentityAfterLinkAndRename() async throws {
    let files = FileManager.default
    for ext in ["otio", "fcpxml", "wav"] {
        let bytes = ext == "wav" ? waveData(seconds: 1) : Data((ext == "otio" ? "converted" : exportedXML).utf8)
        for rename in [false, true] {
            for edit in ["truncate", "rewrite", "substitute", "ok"] {
                let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try files.createDirectory(at: folder, withIntermediateDirectories: false)
                defer { try? files.removeItem(at: folder) }
                let target = folder.appendingPathComponent("Cut." + ext)
                let witness = folder.appendingPathComponent("committed")
                let expected = edit == "truncate" ? Data() : edit == "rewrite" ? Data(repeating: 120, count: bytes.count) : bytes
                @Sendable func afterCommit(_ stage: URL, _ output: URL) throws {
                    try Data(stage.path.utf8).write(to: witness, options: .withoutOverwriting)
                    let before = try #require(try TimelineExchange.readFileInfo(output))
                    if edit == "substitute" {
                        try bytes.write(to: output, options: .atomic)
                    } else if edit != "ok" {
                        let writer = try FileHandle(forWritingTo: output)
                        if edit == "truncate" { try writer.truncate(atOffset: 0) }
                        else { try writer.write(contentsOf: expected) }
                        try writer.synchronize()
                        let code = futimens(writer.fileDescriptor, [before.st_atimespec, before.st_mtimespec])
                        #expect(code == 0)
                        try writer.close()
                    }
                    let after = try #require(try TimelineExchange.readFileInfo(output))
                    #expect((before.st_ino == after.st_ino) == (edit != "substitute"))
                    if edit == "rewrite" {
                        #expect(before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec)
                        #expect(before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec)
                    }
                    if rename { try Data("new occupant".utf8).write(to: stage, options: .withoutOverwriting) }
                }
                let flow = TimelineExchange(bridge: Bridge(), linkFile: { stage, output in
                    #expect(!FileManager.default.fileExists(atPath: witness.path))
                    if rename { return ENOTSUP }
                    guard Darwin.link(stage.path, output.path) == 0 else { return errno }
                    try afterCommit(stage, output)
                    return 0
                }, moveExclusive: { stage, output in
                    #expect(rename && !FileManager.default.fileExists(atPath: witness.path))
                    guard renamex_np(stage.path, output.path, UInt32(RENAME_EXCL)) == 0 else { return errno }
                    try afterCommit(stage, output)
                    return 0
                })
                let result: Value
                do {
                    if ext == "otio" {
                        result = try await flow.exportConverted(to: target, replace: false, rate: 0, capture: {
                            try Data(exportedXML.utf8).write(to: $0)
                        }, adapter: { fields in
                            // The adapter receives a dictionary. Read it as a Value.
                            let input = Value.object(fields)
                            try bytes.write(to: URL(fileURLWithPath: input["path"].text))
                            return ["status": "ok", "path": input["path"], "bytes": .int(bytes.count)]
                        })
                    } else {
                        let stage = folder.appendingPathComponent("stage." + ext)
                        try bytes.write(to: stage)
                        let receipt: Value = ["status": "ok", "path": .string(stage.path), "bytes": .int(bytes.count),
                                              "fileSizeBytes": .int(bytes.count), "durationSeconds": 1, "format": "wav"]
                        result = try flow.publish(receipt, staged: stage, to: target,
                                                  audio: ext == "wav" ? ["format": "wav", "durationSeconds": 1] : nil,
                                                  project: ["projectName": "Cut", "durationSeconds": 1])
                    }
                    #expect(edit == "ok")
                } catch let failure as ToolFailure {
                    result = try Value.string(failure.message).decodedJSON()
                    #expect(edit != "ok")
                }
                let stage = URL(fileURLWithPath: try String(contentsOf: witness, encoding: .utf8))
                #expect(result["path"].text == target.path)
                #expect(try Data(contentsOf: target) == expected)
                if edit == "ok" {
                    #expect(result["status"] == "ok")
                    #expect(try TimelineExchange.readFileInfo(target)?.st_nlink == 1)
                    if !rename { #expect(!files.fileExists(atPath: stage.path)) }
                } else {
                    #expect(result["status"] == "error" && result["uncertain"] == true)
                    #expect(result["stagingPath"].text == stage.path)
                    #expect(files.fileExists(atPath: stage.path))
                }
                if rename { #expect(try Data(contentsOf: stage) == Data("new occupant".utf8)) }
            }
        }
    }
}

@Test func outerConversionPreservesAnUnconfirmedAdapterOutput() async throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: folder) }
    let target = folder.appendingPathComponent("Cut.otio")
    for returned in [false, true] {
        var submissions = 0
        do {
            _ = try await TimelineExchange(bridge: Bridge()).exportConverted(to: target, replace: false, rate: 0, capture: {
                try Data(exportedXML.utf8).write(to: $0)
            }, adapter: { fields in
                // The adapter receives a dictionary. Read it as a Value.
                let request = Value.object(fields)
                submissions += 1
                let output = URL(fileURLWithPath: request["path"].text)
                let stage = output.deletingLastPathComponent().appendingPathComponent("private.otio")
                try Data("competing".utf8).write(to: output)
                try files.linkItem(at: output, to: stage)
                let failure: Value = ["status": "error", "uncertain": true, "path": request["path"],
                                      "stagingPath": .string(stage.path)]
                if returned { return failure }
                throw ToolFailure(try failure.json())
            })
            Issue.record("Unconfirmed adapter output was published")
        } catch let failure as ToolFailure {
            let details = try Value.string(failure.message).decodedJSON()
            #expect(details["uncertain"] == true)
            for field in ["path", "stagingPath"] {
                #expect(try Data(contentsOf: URL(fileURLWithPath: details[field].text)) == Data("competing".utf8))
            }
        }
        #expect(submissions == 1)
        #expect(!files.fileExists(atPath: target.path))
    }
}

@Test func convertedBundlesVerifyRootAndRelativeContentsAfterExclusiveRename() async throws {
    let files = FileManager.default
    let timeline = Data(#"{"target_url":"media/camera.mov"}"#.utf8)
    for edit in ["substitute", "empty", "truncate", "rewrite", "refused", "ok"] {
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let target = folder.appendingPathComponent("Cut.otiod")
        let displaced = folder.appendingPathComponent("displaced")
        let witness = folder.appendingPathComponent("witness")
        let flow = TimelineExchange(bridge: Bridge(), moveExclusive: { stage, output in
            let manager = FileManager.default
            #expect(!manager.fileExists(atPath: witness.path))
            if edit == "refused" {
                try manager.createDirectory(at: output, withIntermediateDirectories: false)
                try manager.moveItem(at: stage, to: displaced)
            } else {
                guard renamex_np(stage.path, output.path, UInt32(RENAME_EXCL)) == 0 else { return errno }
                if edit == "substitute" || edit == "empty" {
                    if edit == "substitute" {
                        try manager.moveItem(at: output, to: displaced)
                        try manager.createDirectory(at: output, withIntermediateDirectories: false)
                    } else {
                        try manager.createDirectory(at: displaced, withIntermediateDirectories: false)
                    }
                    let from = edit == "empty" ? output : displaced
                    let to = edit == "empty" ? displaced : output
                    for name in try manager.contentsOfDirectory(atPath: from.path) {
                        try manager.moveItem(at: from.appendingPathComponent(name), to: to.appendingPathComponent(name))
                    }
                } else if edit == "truncate" {
                    try Data().write(to: output.appendingPathComponent("content.otio"))
                } else if edit == "rewrite" {
                    let media = output.appendingPathComponent("media/camera.mov")
                    let before = try #require(try TimelineExchange.readFileInfo(media))
                    let handle = try FileHandle(forWritingTo: media)
                    try handle.write(contentsOf: Data("modified".utf8))
                    let code = futimens(handle.fileDescriptor, [before.st_atimespec, before.st_mtimespec])
                    #expect(code == 0)
                    try handle.close()
                }
            }
            let info = try #require(try TimelineExchange.readFileInfo(output))
            try Data(String(info.st_ino).utf8).write(to: witness, options: .withoutOverwriting)
            try manager.createDirectory(at: stage, withIntermediateDirectories: false)
            try Data("new occupant".utf8).write(to: stage.appendingPathComponent("keep"))
            return edit == "refused" ? EEXIST : 0
        })
        var stage: URL?
        do {
            let result = try await flow.exportConverted(to: target, replace: false, rate: 0, capture: {
                try Data(exportedXML.utf8).write(to: $0)
            }, adapter: { fields in
                // The adapter receives a dictionary. Read it as a Value.
                let request = Value.object(fields)
                let root = URL(fileURLWithPath: request["path"].text)
                stage = root
                try files.createDirectory(at: root.appendingPathComponent("media"), withIntermediateDirectories: true)
                try timeline.write(to: root.appendingPathComponent("content.otio"))
                try Data("original".utf8).write(to: root.appendingPathComponent("media/camera.mov"))
                return ["status": "ok", "path": request["path"], "bytes": .int(timeline.count + 8)]
            })
            #expect(edit == "ok" && result["status"] == "ok")
            #expect(result["path"].text == target.path && result["bytes"].intValue == timeline.count + 8)
        } catch let failure as ToolFailure {
            let result = try Value.string(failure.message).decodedJSON()
            #expect(edit != "ok" && result["status"] == "error" && result["uncertain"] == true)
            #expect(result["path"].text == target.path && result["stagingPath"].text == stage?.path)
        }
        let info = try #require(try TimelineExchange.readFileInfo(target))
        #expect(try String(contentsOf: witness, encoding: .utf8) == String(info.st_ino))
        let keep = try #require(stage).appendingPathComponent("keep")
        #expect(try Data(contentsOf: keep) == Data("new occupant".utf8))
        if edit == "refused" || edit == "empty" {
            #expect(try files.contentsOfDirectory(atPath: target.path).isEmpty)
        } else {
            #expect(try Data(contentsOf: target.appendingPathComponent("content.otio")) == (edit == "truncate" ? Data() : timeline))
            let media = try Data(contentsOf: target.appendingPathComponent("media/camera.mov"))
            #expect(media == Data((edit == "rewrite" ? "modified" : "original").utf8))
        }
    }
}

@Test func convertedBundlesRefuseLateArchivesAndEvenEmptyDirectories() async throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: folder) }
    let exchange = TimelineExchange(bridge: Bridge())
    for ext in ["otiod", "otioz"] {
        let target = folder.appendingPathComponent("Late." + ext)
        var winner: stat?
        do {
            _ = try await exchange.exportConverted(to: target, replace: true, rate: 0, capture: { source in
                try Data(exportedXML.utf8).write(to: source)
            }, adapter: { fields in
                // The adapter receives a dictionary. Read it as a Value.
                let request = Value.object(fields)
                let stage = URL(fileURLWithPath: request["path"].text)
                if ext == "otiod" {
                    try files.createDirectory(at: stage, withIntermediateDirectories: false)
                    try Data("new".utf8).write(to: stage.appendingPathComponent("content.otio"))
                    try files.createDirectory(at: target, withIntermediateDirectories: false)
                } else {
                    try Data("new".utf8).write(to: stage)
                    try Data("late".utf8).write(to: target)
                }
                winner = try TimelineExchange.readFileInfo(target)
                return ["status": "ok", "path": request["path"], "bytes": 3]
            })
            Issue.record("Late OTIO bundle displaced")
        } catch is ToolFailure {
            let before = try #require(winner)
            let after = try #require(try TimelineExchange.readFileInfo(target))
            #expect(before.st_dev == after.st_dev && before.st_ino == after.st_ino)
            if ext == "otiod" {
                #expect(try files.contentsOfDirectory(atPath: target.path).isEmpty)
            } else {
                #expect(try Data(contentsOf: target) == Data("late".utf8))
            }
        }
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SPLICEKIT_OTIO_PYTHON"] != nil))
func optionalOTIOAdapterImportsTransitionsThroughTheEditingBridge() async throws {
    let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let fixture = package.deletingLastPathComponent()
        .appendingPathComponent("Tests/fixtures/upstream_otio_fcpxml/fcpx_transitions.fcpxml")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let output = folder.appendingPathComponent("Cut.otio")
    let export: Value = ["operation": "export", "source": .string(fixture.path), "path": .string(output.path)]
    _ = try await CompanionTools.run(package.appendingPathComponent("otio-adapter"), arguments: [],
                                     input: JSONEncoder().encode(export))
    let exchange = TimelineExchange(bridge: Bridge())
    let replaced = try await exchange.exportConverted(to: output, replace: true, rate: 0, capture: { source in
        try FileManager.default.copyItem(at: fixture, to: source)
    }, adapter: exchange.convert, exchangeFiles: modelExchange)
    #expect(replaced["path"].text == output.path)
    #expect(replaced["fileExchangeVerified"] == true)
    #expect(replaced["clips"].intValue == 3)
    let replies = [reply(1, importReady), reply(2, capturedEvent), reply(3, importReady), reply(4, importReady),
                   reply(5, importedProject)]
    let requests = try await recordedRequests(replies: replies) { bridge in
        let args = try arguments("import_otio", ["path": .string(output.path)])
        let result = try await TimelineExchange(bridge: bridge).run("import_otio", args)
        let summary = try Value.string(result).decodedJSON()
        #expect(summary["timelines_imported"] == 1)
        #expect(summary["details"].list.first?["clips"] == 3)
        #expect(summary["details"].list.first?["converter"] == "python_adapter")
    }
    #expect(requests.map { $0["method"].text } == ["system.version", "fcpxml.captureImportDestination",
                                                   "system.version", "system.version", "fcpxml.import"])
    #expect(requests.last?["params"]["expectedDestinationToken"] == "Event-A")
    #expect(requests.last?["params"]["requireProject"] == true)
    let xml = try #require(requests.last?["params"]["xml"].stringValue)
    let document = try XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever])
    #expect(try document.nodes(forXPath: "//transition").count == 2)
}

private func waveData(seconds: Int) -> Data {
    let bytes = 16000 * seconds
    var data = Data("RIFF".utf8)
    func append(_ number: Int, bytes: Int) {
        for i in 0..<bytes { data.append(UInt8(truncatingIfNeeded: number >> (8 * i))) }
    }
    append(36 + bytes, bytes: 4)
    data.append(Data("WAVEfmt ".utf8))
    append(16, bytes: 4)
    append(1, bytes: 2)
    append(1, bytes: 2)
    append(8000, bytes: 4)
    append(16000, bytes: 4)
    append(2, bytes: 2)
    append(16, bytes: 2)
    data.append(Data("data".utf8))
    append(bytes, bytes: 4)
    data.append(Data(repeating: 0, count: bytes))
    return data
}

private let exportedXML = """
<fcpxml><resources><format id="f"/><asset id="a" format="f"/></resources>
<project name="Cut"><sequence duration="25/25s" format="f"><spine>
<asset-clip ref="a"/></spine></sequence></project></fcpxml>
"""

@Test func legacyXMLValidatesResourcesAndOnlyAcquiresANewName() throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent("京都 " + UUID().uuidString)
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: folder) }
    let exchange = TimelineExchange(bridge: Bridge(), linkFile: { _, _ in ENOTSUP })
    let stage = folder.appendingPathComponent("Stage.fcpxml")
    let package = folder.appendingPathComponent("Review.fcpxmld")
    try files.createDirectory(at: package, withIntermediateDirectories: false)
    let sidecar = package.appendingPathComponent("notes.xml")
    let prior = Data("concurrent edit".utf8)
    try prior.write(to: sidecar)
    let expected: Value = ["projectName": "Cut", "durationSeconds": 1]
    func receipt(_ bytes: Int) -> Value {
        ["status": "ok", "path": .string(stage.path), "bytes": .int(bytes)]
    }
    let data = Data(exportedXML.utf8)
    let changes = [(#"ref="a""#, #"ref="missing""#), (#"ref="a""#, #"ref="f""#), (#"ref="a""#, ""),
                   (#"id="a""#, #"id="f""#), (#"format="f""#, #"format="a""#), ("Cut", "Other"),
                   ("25/25s", "26/25s"), ("25/25s", "0s"), ("25/25s", "1/0s")]
    let newFile = folder.appendingPathComponent("New.fcpxml")
    for (from, to) in changes {
        let invalid = Data(exportedXML.replacingOccurrences(of: from, with: to).utf8)
        try invalid.write(to: stage)
        #expect(throws: ToolFailure.self) {
            try exchange.publish(receipt(invalid.count), staged: stage, to: newFile, project: expected)
        }
        #expect(!files.fileExists(atPath: newFile.path))
    }
    try data.write(to: stage)
    #expect(throws: ToolFailure.self) { try exchange.publish(receipt(0), staged: stage, to: newFile, project: expected) }
    for destination in [newFile, package.appendingPathComponent("Info.fcpxml")] {
        try data.write(to: stage)
        // The public name was absent at preflight. Another writer has won it.
        try prior.write(to: destination)
        #expect(throws: ToolFailure.self) {
            try exchange.publish(receipt(data.count), staged: stage, to: destination, project: expected)
        }
        #expect(try Data(contentsOf: destination) == prior)
        try files.removeItem(at: destination)
        let result = try exchange.publish(receipt(data.count), staged: stage, to: destination, project: expected)
        #expect(result["path"].text == destination.path)
        #expect(try Data(contentsOf: destination) == data)
        #expect(try Data(contentsOf: sidecar) == prior)
        try files.removeItem(at: destination)
    }
    let empty = Data(#"<fcpxml><project name="Cut"><sequence duration="0s"><spine/></sequence></project></fcpxml>"#.utf8)
    try empty.write(to: stage)
    _ = try exchange.publish(receipt(empty.count), staged: stage, to: newFile, project: ["projectName": "Cut", "durationSeconds": 0])
}

@Test func legacyPackageCaptureStaysOutsideThePackageAndChecksAvailableIdentity() async throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let package = folder.appendingPathComponent("Edit.fcpxmld")
    try files.createDirectory(at: package, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: folder) }
    let target = package.appendingPathComponent("Info.fcpxml")
    let ready: Value = ["capabilities": ["fcpxmlVerifiedPublication": true]]
    let state: Value = ["sequenceName": "Cut", "duration": ["seconds": 1]]
    let requests = try await recordedRequests(replies: [reply(1, ready), reply(2, state), reply(3, ["error": "lost"])]) { bridge in
        let args = try arguments("export_xml", ["path": .string(package.path)])
        await #expect(throws: ToolFailure.self) { try await TimelineExchange(bridge: bridge).run("export_xml", args) }
    }
    #expect(requests.map { $0["method"].text } == ["system.version", "timeline.getDetailedState", "fcpxml.export"])
    let privateName = try #require(requests.last?["params"]["path"].stringValue)
    #expect(!privateName.contains(".fcpxmld/") && privateName.hasSuffix("/Info.fcpxml"))
    #expect(!files.fileExists(atPath: target.path))
    let exchange = TimelineExchange(bridge: Bridge())
    let stage = folder.appendingPathComponent("private.fcpxml")
    let data = Data(exportedXML.utf8)
    try data.write(to: stage)
    let stamp = try #require(try exchange.destinationStamp(stage))
    let recorded = stamp.fields.filter { $0.key != "sha256" }
    var replyFields: [String: Value] = ["status": "ok", "path": .string(stage.path), "bytes": .int(data.count)]
    let project: Value = ["projectName": "Cut", "durationSeconds": 1]
    replyFields["fileIdentity"] = .object(recorded.merging(["inode": -1]) { _, new in new })
    #expect(throws: ToolFailure.self) {
        try exchange.publish(.object(replyFields), staged: stage, to: target, project: project)
    }
    #expect(!files.fileExists(atPath: target.path))
    replyFields["fileIdentity"] = .object(recorded)
    let report = try exchange.publish(.object(replyFields), staged: stage, to: target, project: project)
    #expect(report["fileIdentity"].isNull && report["path"].text == target.path)
    #expect(try Data(contentsOf: target) == data)
}

@Test func legacyXMLChecksChildTimesAndFiniteCompoundExpansion() throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let package = folder.appendingPathComponent("Edit.fcpxmld")
    try files.createDirectory(at: package, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: folder) }
    let staged = folder.appendingPathComponent("stage.fcpxml")
    let target = package.appendingPathComponent("Info.fcpxml")
    let notes = package.appendingPathComponent("notes")
    try Data("keep".utf8).write(to: notes)
    let exchange = TimelineExchange(bridge: Bridge())
    let gap = "<gap duration='2s'/>", ref = "<ref-clip ref='m' duration='2s'/>"
    func project(_ spine: String, _ media: String = "", _ second: String = "") -> String {
        func resource(_ name: String, _ child: String) -> String {
            child.isEmpty ? "" : "<media id='\(name)'><sequence duration='2s'><spine>\(child)</spine></sequence></media>"
        }
        let resources = resource("m", media) + resource("n", second)
        return "<fcpxml><resources>\(resources)</resources><project name='Cut'><sequence duration='2s'><spine>\(spine)</spine></sequence></project></fcpxml>"
    }
    let connected = "<gap duration='2s'><ref-clip ref='m' lane='1' offset='0s' duration='2s'/>" +
                    "<ref-clip ref='m' lane='2' offset='0s' duration='2s'/></gap>"
    let invalid = [project(ref, ref), project(ref, "<ref-clip ref='n' duration='2s'/>", ref),
                   project("<gap/>"), project("<transition/>"), project("<gap duration='1/0s'/>"),
                   project("<gap duration='-1s'/>"), project("<gap duration='2s' offset='1/2147483648s'/>"),
                   project("<gap duration='2s' frameDuration='0s'/>"), project("<timept time='2s'/>"),
                   project("<keyframe time='bogus' value='1dB'/>")]
    for xml in invalid + [project(gap), project(connected, gap)] {
        let data = Data(xml.utf8)
        try data.write(to: staged)
        let result: Value = ["status": "ok", "path": .string(staged.path), "bytes": .int(data.count)]
        let expected: Value = ["projectName": "Cut", "durationSeconds": 2]
        if invalid.contains(xml) {
            #expect(throws: ToolFailure.self) { try exchange.publish(result, staged: staged, to: target, project: expected) }
            #expect(!files.fileExists(atPath: target.path))
        } else {
            _ = try exchange.publish(result, staged: staged, to: target, project: expected)
            #expect(try Data(contentsOf: target) == data)
            try files.removeItem(at: target)
        }
        #expect(try Data(contentsOf: notes) == Data("keep".utf8))
    }
}

@Test func nativeReceiptChecksRationalDurationAndProjectIdentity() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".xml")
    defer { try? FileManager.default.removeItem(at: url) }
    let data = Data(exportedXML.utf8)
    try data.write(to: url)
    let exchange = TimelineExchange(bridge: Bridge())
    let stamp = try #require(try exchange.destinationStamp(url))
    let receipt: Value = ["status": "ok", "path": .string(url.path), "bytes": .int(data.count), "fileIdentity": stamp,
                          "projectName": "Cut", "durationValue": 24, "durationTimescale": 24, "durationSeconds": 1]
    #expect(try exchange.verifyOutput(receipt, url: url, audio: nil) == receipt)
    let incorrect: [[String: Value]] = [["projectName": "Other"], ["projectUID": "wrong"], ["durationValue": 25],
                                        ["durationTimescale": 0], ["durationSeconds": 0], ["status": "cancelled"]]
    for update in incorrect {
        let bad = Value.object(receipt.fields.merging(update) { _, new in new })
        #expect(throws: ToolFailure.self) { try exchange.verifyOutput(bad, url: url, audio: nil) }
    }
}

@Test func fileRevisionsDetectChangedBytesAndSubstitutedXMLAndMusic() throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: folder) }
    let exchange = TimelineExchange(bridge: Bridge(), fileInfo: { url in
        guard var info = try TimelineExchange.readFileInfo(url) else { return nil }
        info.st_mtimespec = timespec(tv_sec: 1_700_000_000, tv_nsec: 0)
        info.st_ctimespec = info.st_mtimespec
        return info
    })
    for audio in [false, true] {
        let url = folder.appendingPathComponent(audio ? "Edit.wav" : "Edit.fcpxml")
        let original = Data((audio ? "audio" : exportedXML).utf8)
        let other = Data((audio ? "other" : exportedXML.replacingOccurrences(of: "25/25s", with: "24/24s")).utf8)
        try original.write(to: url)
        let stamp = try #require(try exchange.destinationStamp(url))
        let params: [String: Value]? = audio ? ["format": "wav", "durationSeconds": 2] : nil
        var reply: [String: Value] = ["status": "ok", "path": .string(url.path), "fileIdentity": stamp]
        let fields: [String: Value] = audio
            ? ["format": "wav", "durationSeconds": 2, "fileSizeBytes": .int(original.count), "durationToleranceSeconds": 0.1,
               "requestedDurationSeconds": 2, "fittedDurationSeconds": 2, "actualDurationSeconds": 2]
            : ["projectName": "Cut", "durationSeconds": 1, "durationValue": 1, "durationTimescale": 1, "bytes": .int(original.count)]
        reply.merge(fields) { _, new in new }
        let receipt = Value.object(reply)
        #expect(try exchange.verifyOutput(receipt, url: url, audio: params) == receipt)
        let recovery = url.appendingPathExtension("saved")
        try other.write(to: recovery)
        let approved = try #require(try exchange.destinationStamp(recovery))
        var fieldsWithSwap = receipt.fields
        fieldsWithSwap["fileExchangeVerified"] = true
        fieldsWithSwap["recoveryPath"] = .string(recovery.path)
        let swapped = Value.object(fieldsWithSwap)
        #expect(try exchange.verifyOutput(swapped, url: url, audio: params, approved: approved) == swapped)
        for flag: Value in [.null, false, 1, "true"] {
            fieldsWithSwap["fileExchangeVerified"] = flag.isNull ? nil : flag
            #expect(throws: ToolFailure.self) {
                try exchange.verifyOutput(.object(fieldsWithSwap), url: url, audio: params, approved: approved)
            }
        }
        try original.write(to: recovery)
        #expect(throws: ToolFailure.self) { try exchange.verifyOutput(swapped, url: url, audio: params, approved: approved) }
        var changed = stamp.fields
        changed["ctimeNS"] = .int(1_700_000_000_000_000_001)
        for bad: Value in [.null, .object(changed)] {
            reply["fileIdentity"] = bad
            #expect(throws: ToolFailure.self) { try exchange.verifyOutput(.object(reply), url: url, audio: params) }
        }
        let writer = try FileHandle(forWritingTo: url)
        try writer.write(contentsOf: other)
        try writer.close()
        let revised = try #require(try exchange.destinationStamp(url))
        #expect(revised["sha256"] != stamp["sha256"])
        #expect(revised.fields.filter { $0.key != "sha256" } == stamp.fields.filter { $0.key != "sha256" })
        #expect(throws: ToolFailure.self) { try exchange.verifyOutput(receipt, url: url, audio: params) }
        try original.write(to: url, options: .atomic)
        #expect(throws: ToolFailure.self) { try exchange.verifyOutput(receipt, url: url, audio: params) }
        #expect(try Data(contentsOf: url) == original)
    }
}

@Test func existingProjectAndPackageNeedARealPublicationCapability() async throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let package = folder.appendingPathComponent("Cut.fcpxmld")
    try files.createDirectory(at: package, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: folder) }
    let original = Data(exportedXML.utf8)
    for target in [folder.appendingPathComponent("interview.mov"), package.appendingPathComponent("other.fcpxml"),
                   folder.appendingPathComponent("blank.xml")] {
        try (target.pathExtension == "xml" ? Data() : original).write(to: target)
        let args = try arguments("export_xml", ["path": .string(target.path), "replace_existing": true])
        let requests = try await recordedRequests(replies: []) { bridge in
            await #expect(throws: ToolFailure.self) { try await EditingWorkflows(bridge: bridge).call("export_xml", args) }
        }
        #expect(requests.isEmpty)
    }
    for path in [folder.appendingPathComponent("Cut.fcpxml"), package] {
        let target = path == package ? path.appendingPathComponent("Info.fcpxml") : path
        try original.write(to: target)
        for flag: Value in [.null, false, 1, "true"] {
            let version: Value = flag.isNull ? [:] : ["capabilities": ["fcpxmlVerifiedPublication": flag]]
            let requests = try await recordedRequests(replies: [reply(1, version)]) { bridge in
                let flow = EditingWorkflows(bridge: bridge)
                let input: [String: Value] = ["path": .string(path.path)]
                await #expect(throws: ToolFailure.self) { try await flow.call("export_xml", arguments("export_xml", input)) }
                await #expect(throws: ToolFailure.self) { try await flow.call("export_otio", arguments("export_otio", input)) }
                let explicit = try arguments("export_otio", ["path": .string(path.path), "replace_existing": true])
                await #expect(throws: ToolFailure.self) { try await flow.call("export_otio", explicit) }
            }
            #expect(requests.map { $0["method"].text } == ["system.version"])
            #expect(try Data(contentsOf: target) == original)
        }
    }
}

@Test func retainedNativeStageSurvivesTheClientErrorPathWithoutReplay() async throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: folder) }
    let flags: Value = ["fileRevisionVerified": true, "fcpxmlVerifiedPublication": true,
                        "fcpxmlStructureVerified": true, "flexMusicSafePublication": true,
                        "flexMusicVerifiedDuration": true, "fileExchangeVerified": true]
    for name in ["export_xml", "flexmusic_render_to_file", "export_otio"] {
        let audio = name == "flexmusic_render_to_file"
        let target = folder.appendingPathComponent(audio ? "Cut.wav" : name == "export_otio" ? "Cut.otio" : "Cut.fcpxml")
        let stage = folder.appendingPathComponent(".retained-" + target.lastPathComponent)
        let bytes = audio ? Data("unverified render".utf8) : Data()
        try bytes.write(to: stage)
        try Data(exportedXML.utf8).write(to: target)
        let before = try TimelineExchange.readFileInfo(target)
        let message = "Could not verify output. Inspect \(stage.path)"
        let details: Value = ["error": .string(message), "stagingPath": .string(stage.path)]
        let error: Value = ["jsonrpc": "2.0", "id": 2, "error": ["code": -32000, "message": .string(message), "data": details]]
        let input: [String: Value] = audio
            ? ["song_uid": "song", "duration_seconds": 1, "format": "wav", "output_path": .string(target.path), "replace_existing": true]
            : ["path": .string(target.path), "replace_existing": true]
        let args = try arguments(name, input)
        let requests = try await recordedRequests(replies: [reply(1, ["capabilities": flags]), error]) { bridge in
            do {
                _ = try await TimelineExchange(bridge: bridge).run(name, args)
                Issue.record("A retained staging file was reported as a successful export")
            } catch let failure as ToolFailure {
                let lines = failure.message.split(separator: "\n", maxSplits: 1)
                #expect(lines.first == message[...])
                let data = try #require(lines.last)
                #expect(try Value.string(String(data)).decodedJSON() == details)
            }
        }
        #expect(requests.map { $0["method"].text } == ["system.version", audio ? "flexmusic.renderToFile" : "fcpxml.export"])
        #expect(try Data(contentsOf: stage) == bytes)
        #expect(try TimelineExchange.readFileInfo(target)?.st_ino == before?.st_ino)
        #expect(try Data(contentsOf: target) == Data(exportedXML.utf8))
    }
}

@Test func nativeReplacementRequiresExchangeSupportAndPreservesRPCConflicts() async throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: folder) }
    for audio in [false, true] {
        let target = folder.appendingPathComponent(audio ? "Edit.wav" : "Edit.fcpxml")
        let recovery = target.appendingPathExtension("saved")
        try Data(exportedXML.utf8).write(to: target)
        try Data("winner".utf8).write(to: recovery)
        let name = audio ? "flexmusic_render_to_file" : "export_xml"
        let input: [String: Value] = audio
            ? ["song_uid": "song", "duration_seconds": 2, "format": "wav", "output_path": .string(target.path), "replace_existing": true]
            : ["path": .string(target.path), "replace_existing": true]
        let args = try arguments(name, input)
        var flags: [String: Value] = ["fileRevisionVerified": true, "fcpxmlVerifiedPublication": true,
                                      "fcpxmlStructureVerified": true, "flexMusicSafePublication": true,
                                      "flexMusicVerifiedDuration": true]
        for flag: Value in [.null, false, 1, "true"] {
            flags["fileExchangeVerified"] = flag.isNull ? nil : flag
            let requests = try await recordedRequests(replies: [reply(1, ["capabilities": .object(flags)])]) { bridge in
                await #expect(throws: ToolFailure.self) { try await TimelineExchange(bridge: bridge).run(name, args) }
            }
            #expect(requests.map { $0["method"].text } == ["system.version"])
        }
        flags["fileExchangeVerified"] = true
        let message = "Save conflict. Inspect \(target.path) and \(recovery.path)."
        let details: Value = ["status": "error", "uncertain": true, "fileExchangeVerified": false, "error": .string(message),
                              "path": .string(target.path), "recoveryPath": .string(recovery.path)]
        let conflict: Value = ["jsonrpc": "2.0", "id": 2,
                               "error": ["code": -32000, "message": .string(message), "data": details]]
        let requests = try await recordedRequests(replies: [reply(1, ["capabilities": .object(flags)]), conflict]) { bridge in
            do {
                _ = try await TimelineExchange(bridge: bridge).run(name, args)
                Issue.record("Unconfirmed exchange was reported as successful")
            } catch let error as ToolFailure {
                let fields = error.message.split(separator: "\n", maxSplits: 1)
                #expect(fields.first == message[...])
                let data = try #require(fields.last)
                #expect(try Value.string(String(data)).decodedJSON() == details)
            }
        }
        let method = audio ? "flexmusic.renderToFile" : "fcpxml.export"
        #expect(requests.map { $0["method"].text } == ["system.version", method])
        let stale: Value = ["status": "ok", "path": .string(target.path), "fileExchangeVerified": true,
                            "recoveryPath": .string(recovery.path), "fileSizeBytes": .int(exportedXML.utf8.count),
                            "bytes": .int(exportedXML.utf8.count)]
        let calls = try await recordedRequests(replies: [reply(1, ["capabilities": .object(flags)]), reply(2, stale)]) { bridge in
            do {
                _ = try await TimelineExchange(bridge: bridge).run(name, args)
                Issue.record("A stale recovery entry was reported as verified")
            } catch let error as ToolFailure {
                let failure = try Value.string(error.message).decodedJSON()
                for key in ["path", "recoveryPath", "status", "uncertain", "fileExchangeVerified"] {
                    #expect(failure[key] == details[key])
                }
            }
        }
        #expect(calls.map { $0["method"].text } == ["system.version", method])
        #expect(try Data(contentsOf: target) == Data(exportedXML.utf8))
        #expect(try Data(contentsOf: recovery) == Data("winner".utf8))
    }
}

private struct WireDestination: Decodable {
    let device, inode, size, mtimeNS, ctimeNS: Int
    let sha256: String
}

private func destinationOnWire(_ data: Data) throws -> WireDestination {
    struct Envelope: Decodable {
        struct Params: Decodable { let expectedDestination: WireDestination }
        let params: Params
    }
    let line = try #require(data.split(separator: 10).last)
    return try JSONDecoder().decode(Envelope.self, from: Data(line)).params.expectedDestination
}

@Test func packageReplacementSendsRecordedFileIdentity() async throws {
    let files = FileManager.default
    let package = files.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".fcpxmld")
    try files.createDirectory(at: package, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: package) }
    let target = package.appendingPathComponent("Info.fcpxml")
    let sidecar = package.appendingPathComponent("notes")
    let original = Data(exportedXML.utf8)
    try original.write(to: target)
    try Data("keep".utf8).write(to: sidecar)
    var info = stat()
    let inspected = lstat(target.path, &info)
    try #require(inspected == 0)
    let expected = ["device": Int(info.st_dev), "inode": Int(info.st_ino), "size": Int(info.st_size),
                    "mtimeNS": info.st_mtimespec.tv_sec * 1_000_000_000 + info.st_mtimespec.tv_nsec,
                    "ctimeNS": info.st_ctimespec.tv_sec * 1_000_000_000 + info.st_ctimespec.tv_nsec]
    let ready: Value = ["capabilities": ["fcpxmlVerifiedPublication": true, "fcpxmlStructureVerified": true,
                                          "fileRevisionVerified": true, "fileExchangeVerified": true]]
    let requests = try await recordedRequests(replies: [reply(1, ready), reply(2, ["error": "Destination changed"])],
                                               inspectWire: { data in
        let stamp = try destinationOnWire(data)
        #expect(["device": stamp.device, "inode": stamp.inode, "size": stamp.size,
                 "mtimeNS": stamp.mtimeNS, "ctimeNS": stamp.ctimeNS] == expected)
        #expect(stamp.sha256 == SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined())
    }) { bridge in
        let args = try arguments("export_xml", ["path": .string(package.path), "replace_existing": true])
        await #expect(throws: ToolFailure.self) { try await EditingWorkflows(bridge: bridge).call("export_xml", args) }
    }
    #expect(requests.map { $0["method"].text } == ["system.version", "fcpxml.export"])
    #expect(requests.last?["params"]["path"].text == target.path)
    #expect(requests.last?["params"]["replaceExisting"] == true)
    #expect(try Data(contentsOf: target) == original)
    #expect(try Data(contentsOf: sidecar) == Data("keep".utf8))
    try files.removeItem(at: target)
    let absent = try await recordedRequests(replies: [reply(1, ready), reply(2, ["error": "Destination occupied"])]) { bridge in
        let args = try arguments("export_xml", ["path": .string(package.path), "replace_existing": true])
        await #expect(throws: ToolFailure.self) { try await EditingWorkflows(bridge: bridge).call("export_xml", args) }
    }
    #expect(absent.last?["params"]["replaceExisting"] == false)
    #expect(absent.last?["params"]["expectedDestination"].isNull == true)
    #expect(try Data(contentsOf: sidecar) == Data("keep".utf8))
}

@Test func projectReplacementSendsExactNanosecondsOnTheRealWire() async throws {
    let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".fcpxml")
    let original = Data(exportedXML.utf8)
    try original.write(to: target)
    defer { try? FileManager.default.removeItem(at: target) }
    // These adjacent values collapse to one Double. Supply them before stamp
    // construction so the test is independent of the volume's precision.
    let mtimeNS = 1_700_000_000_123_456_789
    let ctimeNS = 1_700_000_000_123_456_790
    #expect(Int(Double(mtimeNS)) != mtimeNS)
    #expect(Int(Double(ctimeNS)) != ctimeNS)
    let ready: Value = ["capabilities": ["fcpxmlVerifiedPublication": true, "fcpxmlStructureVerified": true,
                                          "fileRevisionVerified": true, "fileExchangeVerified": true]]
    let requests = try await recordedRequests(replies: [reply(1, ready), reply(2, ["error": "Destination changed"])],
                                               inspectWire: { data in
        let stamp = try destinationOnWire(data)
        #expect(stamp.mtimeNS == mtimeNS)
        #expect(stamp.ctimeNS == ctimeNS)
    }) { bridge in
        let exchange = TimelineExchange(bridge: bridge, fileInfo: { url in
            guard var info = try TimelineExchange.readFileInfo(url) else { return nil }
            if url.path == target.path {
                info.st_mtimespec = timespec(tv_sec: 1_700_000_000, tv_nsec: 123_456_789)
                info.st_ctimespec = timespec(tv_sec: 1_700_000_000, tv_nsec: 123_456_790)
            }
            return info
        })
        let args = try arguments("export_xml", ["path": .string(target.path), "replace_existing": true])
        await #expect(throws: ToolFailure.self) { try await exchange.run("export_xml", args) }
    }
    #expect(requests.map { $0["method"].text } == ["system.version", "fcpxml.export"])
    #expect(try Data(contentsOf: target) == original)
}

@Test func legacyMusicRequiresAnIndependentDecodeBeforeExclusivePublication() throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: folder) }
    let stage = folder.appendingPathComponent("stage.wav")
    let destination = folder.appendingPathComponent("music.wav")
    let exchange = TimelineExchange(bridge: Bridge(), linkFile: { _, _ in EPERM })
    let params: [String: Value] = ["format": "wav", "durationSeconds": 2]
    func receipt(_ bytes: Int) -> Value {
        ["status": "ok", "path": .string(stage.path), "format": "wav", "durationSeconds": 2, "fileSizeBytes": .int(bytes)]
    }
    let short = waveData(seconds: 1)
    try short.write(to: stage)
    #expect(throws: ToolFailure.self) { try exchange.publish(receipt(short.count), staged: stage, to: destination, audio: params) }
    #expect(!files.fileExists(atPath: destination.path))
    let full = waveData(seconds: 2)
    try full.write(to: stage)
    try short.write(to: destination)
    #expect(throws: ToolFailure.self) { try exchange.publish(receipt(full.count), staged: stage, to: destination, audio: params) }
    #expect(try Data(contentsOf: destination) == short)
    try files.removeItem(at: destination)
    let result = try exchange.publish(receipt(full.count), staged: stage, to: destination, audio: params)
    #expect(result["actualDurationSeconds"].number == 2)
    #expect(try Data(contentsOf: destination) == full)
}

@Test func flexMusicRequiresItsOwnPublisherBeforeReplacingAudio() async throws {
    let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    let audio = Data("original".utf8)
    try audio.write(to: output)
    defer { try? FileManager.default.removeItem(at: output) }
    let name = "flexmusic_render_to_file"
    var options: [String: Value] = ["song_uid": "song", "duration_seconds": 2,
                                    "output_path": .string(output.path), "format": "wav"]
    let defaults = try arguments(name, options)
    options["replace_existing"] = true
    let explicit = try arguments(name, options)
    for flag: Value in [.null, false, 1, "true"] {
        var capabilities: [String: Value] = ["flexMusicSafePublication": true]
        if !flag.isNull { capabilities["flexMusicVerifiedDuration"] = flag }
        let requests = try await recordedRequests(replies: [reply(1, ["capabilities": .object(capabilities)])]) { bridge in
            let flow = EditingWorkflows(bridge: bridge)
            await #expect(throws: ToolFailure.self) { try await flow.call(name, defaults) }
            await #expect(throws: ToolFailure.self) { try await flow.call(name, explicit) }
        }
        #expect(requests.map { $0["method"].text } == ["system.version"])
    }
    let protected: Value = ["capabilities": ["flexMusicSafePublication": true, "flexMusicVerifiedDuration": true,
                                              "fileRevisionVerified": true, "fileExchangeVerified": true]]
    let rejected: Value = ["error": "Cannot render over source media"]
    let outcomes: [[Value]] = [[reply(2, rejected)], []]
    for tail in outcomes {
        let requests = try await recordedRequests(replies: [reply(1, protected)] + tail) { bridge in
            await #expect(throws: ToolFailure.self) { try await EditingWorkflows(bridge: bridge).call(name, explicit) }
        }
        #expect(requests.map { $0["method"].text } == ["system.version", "flexmusic.renderToFile"])
        #expect(requests.last?["params"]["replaceExisting"] == true)
        #expect(requests.last?["params"]["outputPath"].text == output.path)
        #expect(try Data(contentsOf: output) == audio)
    }
    let exchange = TimelineExchange(bridge: Bridge())
    let stamp = try #require(try exchange.destinationStamp(output))
    let receipt: Value = ["status": "ok", "path": .string(output.path), "format": "wav", "durationSeconds": 2,
                          "fileIdentity": stamp,
                          "requestedDurationSeconds": 2, "fittedDurationSeconds": 2, "actualDurationSeconds": 2.05,
                          "durationToleranceSeconds": 0.1, "fileSizeBytes": .int(audio.count)]
    let params: [String: Value] = ["format": "wav", "durationSeconds": 2]
    #expect(try exchange.verifyOutput(receipt, url: output, audio: params) == receipt)
    let invalid: [[String: Value]] = [["requestedDurationSeconds": 1], ["fittedDurationSeconds": 1],
                                     ["actualDurationSeconds": 1], ["actualDurationSeconds": true],
                                     ["actualDurationSeconds": .null], ["fittedDurationSeconds": 1.92, "actualDurationSeconds": 2.08],
                                     ["status": "cancelled"], ["durationToleranceSeconds": 10]]
    for changes in invalid {
        let wrong = Value.object(receipt.fields.merging(changes) { _, new in new })
        #expect(throws: ToolFailure.self) { try exchange.verifyOutput(wrong, url: output, audio: params) }
    }
    // A syntactically valid receipt cannot confirm a publisher that left the old file untouched.
    let requests = try await recordedRequests(replies: [reply(1, protected), reply(2, receipt)]) { bridge in
        await #expect(throws: ToolFailure.self) { try await EditingWorkflows(bridge: bridge).call(name, explicit) }
    }
    #expect(requests.last?["params"]["outputPath"].text == output.path)
    #expect(requests.last?["params"]["expectedDestination"] == stamp)
}

@Test func legacyMusicRendererSeesOnlyANewPrivateFile() async throws {
    let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    defer { try? FileManager.default.removeItem(at: output) }
    let name = "flexmusic_render_to_file"
    let args = try arguments(name, ["song_uid": "song", "duration_seconds": 2, "format": "wav",
                                    "output_path": .string(output.path), "replace_existing": true])
    let legacy: Value = ["capabilities": ["otioTimelineConversionV2": true]]
    let requests = try await recordedRequests(replies: [reply(1, legacy), reply(2, ["error": "failed"])]) { bridge in
        await #expect(throws: ToolFailure.self) { try await EditingWorkflows(bridge: bridge).call(name, args) }
    }
    #expect(requests.map { $0["method"].text } == ["system.version", "flexmusic.renderToFile"])
    #expect(requests.last?["params"]["replaceExisting"] == false)
    let staged = try #require(requests.last?["params"]["outputPath"].stringValue)
    #expect(staged != output.path)
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: staged).deletingLastPathComponent().path))
}

@Test func repeatedFrameActionsStayInOneGuardedNativeBatch() async throws {
    let actions: Value = [["type": "playback", "action": "nextFrame", "repeat": 30],
                          ["type": "playback", "action": "prevFrame10", "repeat": 100]]
    let requests = try await recordedRequests(replies: [reply(1, timelineReady), reply(2, guardedResult([30, 100]))]) { bridge in
        let args = try arguments("batch_timeline_actions", ["actions": .string(try actions.json())])
        let summary = try await EditingWorkflows(bridge: bridge).call("batch_timeline_actions", args)
        #expect(summary.contains("Executed 2 actions"))
    }
    #expect(requests.map { $0["method"].text } == ["system.version", "timeline.batchActions"])
    #expect(requests[1]["params"]["actions"] == actions)
}

private let bladeTarget: Value = ["status": "ok", "frameRate": 50, "sequenceHandle": "P", "revision": "layout",
                                  "startSeconds": 3600, "endSeconds": 3610]

@Test func shiftedBeatsRespectProjectRateAndRequestedRange() async throws {
    let requests = try await recordedRequests(replies: [reply(1, timelineReady), reply(2, bladeTarget), reply(3, timelineReady),
        reply(4, ["status": "ok", "applied": 1, "count": 1, "completedIndices": [0], "skippedIndices": [],
                  "cuts": [["success": true, "timelineTime": 3601.1]]])]) { bridge in
        let args = try arguments("beat_sync_blade", ["file_path": "音楽.wav", "offset_frames": 5, "range_end": 2])
        let text = try await AudioWorkflows(bridge: bridge).run("beat_sync_blade", args) { _, _ in Data(#"{"bars":[1,2]}"#.utf8) }
        #expect(text.contains("Applied 1/1"))
    }
    #expect(requests.map { $0["method"].text } == ["system.version", "timeline.captureBladeTarget", "system.version", "timeline.bladeAtTimes"])
    #expect(requests.last?["params"]["expectedSequenceHandle"] == "P")
    #expect(requests.last?["params"]["expectedFrameRate"] == 50)
    #expect(requests.last?["params"]["expectedRevision"] == "layout")
    #expect(requests.last?["params"]["times"] == [1.1])
}

@Test func beatAnalysisCannotSwitchTargetsAtZeroOrNonzeroShift() async throws {
    for shift in [0, 5] {
        let replies = [reply(1, timelineReady), reply(2, bladeTarget), reply(3, ["analyzing": true]),
                       reply(4, timelineReady), reply(5, ["error": "layout switched"])]
        let requests = try await recordedRequests(replies: replies) { bridge in
            let args = try arguments("beat_sync_blade", ["file_path": "song.wav", "offset_frames": .int(shift)])
            do {
                _ = try await AudioWorkflows(bridge: bridge).run("beat_sync_blade", args) { helper, _ in
                    #expect(helper == "structure-analyzer")
                    let barrier = try await bridge.call(BridgeRequest("fixture.analysis"))
                    #expect(barrier["analyzing"] == true)
                    return Data(#"{"bars":[1]}"#.utf8)
                }
                Issue.record("A changed beat target was accepted")
            } catch let failure as ToolFailure {
                #expect(failure.message.contains("layout switched"))
            }
        }
        #expect(requests.map { $0["method"].text } == ["system.version", "timeline.captureBladeTarget", "fixture.analysis",
                                                       "system.version", "timeline.bladeAtTimes"])
        #expect(requests.last?["params"]["expectedSequenceHandle"] == "P")
        #expect(requests.last?["params"]["expectedRevision"] == "layout")
        #expect(requests.last?["params"]["times"].list.first?.number == 1 + Double(shift) / 50)
    }
    let old: Value = ["capabilities": ["guardedTimelineActions": true]]
    for replies in [[reply(1, old)], [reply(1, timelineReady), reply(2, ["status": "ok", "frameRate": 50])]] {
        let requests = try await recordedRequests(replies: replies) { bridge in
            let args = try arguments("beat_sync_blade", ["file_path": "song.wav"])
            await #expect(throws: ToolFailure.self) {
                try await AudioWorkflows(bridge: bridge).run("beat_sync_blade", args) { _, _ in
                    Issue.record("Analyzer ran before binding a project")
                    return Data()
                }
            }
        }
        #expect(requests.count == replies.count)
    }
    let offline = try await recordedRequests(replies: []) { bridge in
        let args = try arguments("beat_sync_blade", ["file_path": "song.wav", "dry_run": true])
        let text = try await AudioWorkflows(bridge: bridge).run("beat_sync_blade", args) { _, _ in Data(#"{"bars":[1]}"#.utf8) }
        #expect(text.contains("Planned cuts"))
    }
    #expect(offline.isEmpty)
}

@Test func subprocessFailuresPreserveDiagnosticsAndStatus() async throws {
    let shell = URL(fileURLWithPath: "/bin/sh")
    for (command, expected) in [(#"echo '{"error":"No audio tracks"}'; exit 1"#, "No audio tracks"),
                                ("echo 'decoder failed' >&2; exit 1", "decoder failed"),
                                ("exit 7", "exit status 7")] {
        do {
            _ = try await CompanionTools.run(shell, arguments: ["-c", command])
            Issue.record("Unexpected subprocess success")
        } catch let error as ToolFailure {
            #expect(error.message.contains(expected))
        }
    }
}

@Test func subprocessTimeoutAndCancellationAreDistinct() async throws {
    let sleep = URL(fileURLWithPath: "/bin/sleep")
    await #expect(throws: ToolFailure.self) {
        try await CompanionTools.run(sleep, arguments: ["3"], timeout: 0.05)
    }
    let task = Task { try await CompanionTools.run(sleep, arguments: ["3"], timeout: 1) }
    try await Task.sleep(for: .milliseconds(100))
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
}

@Test func dynamicToolsBelongToRegisteredPluginNamespaces() async throws {
    let methods: Value = ["methods": [["name": "org.example.colors.grade", "pluginId": "org.example.colors", "readOnly": true],
                                     ["name": "org.example.audio.meters"], ["name": "unowned.method"]]]
    let manifests: Value = ["plugins": ["org.example.audio": ["name": "Meters"]]]
    let requests = try await recordedRequests(replies: [reply(1, methods), reply(2, manifests), reply(3, ["methods": []])]) { bridge in
        let registry = PluginTools()
        let tools = await registry.discover(from: bridge)
        #expect(tools.map(\.name) == ["plugin_org_example_audio_meters", "plugin_org_example_colors_grade"])
        #expect(await registry.method(named: "plugin_org_example_audio_meters") == "org.example.audio.meters")
        let refreshedCount = try await registry.reload(from: bridge)
        #expect(refreshedCount == 0)
        #expect(await registry.method(named: "plugin_org_example_audio_meters") == nil)
    }
    #expect(requests.map { $0["method"].text } == ["plugin.listMethods", "plugin.list", "plugin.listMethods"])
}

@Test func statusToolsWaitForTheJobInOneCall() async throws {
    let cases: [(tool: String, method: String, arguments: [String: Value], key: String, running: Value)] = [
        ("get_transcript", "transcript.getState", [:], "status", "transcribing"),
        ("get_caption_state", "captions.getState", [:], "status", "generating"),
        ("import_url_status", "urlImport.status", ["job_id": "job"], "state", "downloading"),
    ]
    for item in cases {
        let replies = [item.running, item.running, "done"].enumerated().map { reply($0 + 1, [item.key: $1]) }
        for (seconds, expected) in [(Value.int(25), 3), (0, 1)] {
            var values = item.arguments
            values["wait_seconds"] = seconds
            let requests = try await recordedRequests(replies: replies) { bridge in
                let text = try await EditingWorkflows(bridge: bridge, pollInterval: .milliseconds(1))
                    .call(item.tool, arguments(item.tool, values))
                #expect(text.contains(expected == 3 ? "done" : item.running.text))
            }
            #expect(requests.map { $0["method"].text } == Array(repeating: item.method, count: expected))
        }
        // Nothing to wait for, and a wait no client would sit through.
        let idle = try await recordedRequests(replies: [reply(1, ["status": "idle"])]) { bridge in
            let flow = EditingWorkflows(bridge: bridge)
            for seconds: Value in [-1, 26] {
                let args = try arguments(item.tool, item.arguments.merging(["wait_seconds": seconds]) { $1 })
                await #expect(throws: ToolFailure.self) { try await flow.call(item.tool, args) }
            }
            _ = try await flow.call(item.tool, arguments(item.tool, item.arguments.merging(["wait_seconds": 25]) { $1 }))
        }
        #expect(idle.count == 1)
    }
}

@Test func waitingStopsAtTheDeadlineWithTheLatestState() async throws {
    let started = ContinuousClock.now
    let replies = (1...3).map { reply($0, ["status": "transcribing", "wordCount": .int($0)]) }
    var latest: Value = .null
    let requests = try await recordedRequests(replies: replies) { bridge in
        let flow = EditingWorkflows(bridge: bridge, pollInterval: .milliseconds(200))
        let text = try await flow.call("get_caption_state", arguments("get_caption_state", ["wait_seconds": 0.3]))
        latest = try Value.string(text).decodedJSON()
    }
    // A busy machine can oversleep, so there may be two checks or three.
    #expect((2...3).contains(requests.count))
    #expect(latest == ["status": "transcribing", "wordCount": .int(requests.count)])
    #expect(ContinuousClock.now - started >= .milliseconds(300))
    #expect(ContinuousClock.now - started < .seconds(10))
}

@Test func onlyStatusReadsRepeatWhileWaiting() async throws {
    // Arguments a tool doesn't declare still reach it, so an import must ignore the wait.
    let running: Value = ["job_id": "job", "state": "queued"]
    for wait: Value in [10, 99] {
        let args = try arguments("import_url", ["url": "https://example.com/a.mp4", "wait_until_complete": false, "wait_seconds": wait])
        let requests = try await recordedRequests(replies: (1...3).map { reply($0, running) }) { bridge in
            _ = try await EditingWorkflows(bridge: bridge, pollInterval: .milliseconds(1)).call("import_url", args)
        }
        #expect(requests.map { $0["method"].text } == ["urlImport.start"])
    }
    // A wait shorter than the polling interval still looks again before it ends.
    let short = try await recordedRequests(replies: [reply(1, ["status": "transcribing"]), reply(2, ["status": "ready"])]) { bridge in
        let args = try arguments("get_caption_state", ["wait_seconds": 0.4])
        let text = try await EditingWorkflows(bridge: bridge).call("get_caption_state", args)
        #expect(text.contains("ready"))
    }
    #expect(short.count == 2)
}

@Test func acceptsClientsWithObjectCapabilities() throws {
    // Codex's opening message. The SDK alone can't read the experimental entry.
    let codex = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{"experimental":{"codex/auth-change":{}},"elicitation":{"form":{},"url":{}}},"clientInfo":{"name":"codex-mcp-client","version":"0.177.3"}}}"#.utf8)
    #expect(throws: (any Error).self) { try JSONDecoder().decode(Request<Initialize>.self, from: codex) }
    let request = try JSONDecoder().decode(Request<Initialize>.self, from: ClientTransport.readable(codex))
    #expect(request.params.clientInfo.name == "codex-mcp-client")
    #expect(request.params.capabilities.elicitation != nil)

    let call = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"arguments":{"text":"\"experimental\""}}}"#.utf8)
    #expect(ClientTransport.readable(call) == call)
}
