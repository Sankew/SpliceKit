import Foundation
import MCP

struct EditingWorkflows {
    let bridge: Bridge
    /// Some clients allow a tool call 60 seconds, and the last check can itself take the
    /// bridge's 30 before giving up.
    static let longestWait = 25.0
    /// The only requests that may repeat. Each reads a job's state and changes nothing.
    static let waitable: Set = ["transcript.getState", "captions.getState", "urlImport.status"]
    var pollInterval = Duration.milliseconds(500)

    func call(_ name: String, _ a: Arguments) async throws -> String {
        if let request = try editingRequest(name, a) {
            let result = try await settledResult(request, within: a["wait_seconds"].number)
            return try formatEditingResult(name, result, a)
        }
        switch name {
        case "set_inspector_property":
            guard a["at_playhead"] == true else { throw ToolFailure("clip_handle requires at_playhead=true.") }
            func numeric(_ value: Value) -> Bool {
                (value.intValue != nil || value.doubleValue != nil) && value.number.isFinite
            }
            guard a["property"] == "volume", numeric(a["value"]), a["value"].number >= 0 else {
                throw ToolFailure("Timed volume writes require non-negative linear gain.")
            }
            var params: [String: Value] = ["property": "volume", "value": a["value"], "atPlayhead": true]
            if a["clip_handle"].truthy { params["clipHandle"] = a["clip_handle"] }
            let result = try await bridge.guardedCall(BridgeRequest("inspector.set", params),
                                                       requiring: ["volumeAtPlayhead", "volumeKeyframeVerified",
                                                                   "volumeCurveVerified"])
            guard result["status"] == "ok", result["property"] == "volume",
                  !result["warning"].truthy, result["atPlayhead"] == true,
                  result["volumeCurveVerified"] == true, !result.rejectsEdit,
                  result["keyframeVerified"] == true, result["clipHandle"].stringValue?.isEmpty == false,
                  !a["clip_handle"].truthy || result["clipHandle"] == a["clip_handle"],
                  numeric(result["value"]), abs(result["value"].number - a["value"].number) <= 0.000001,
                  numeric(result["playheadTime"]["seconds"]), numeric(result["localTime"]["seconds"]) else {
                throw ToolFailure("Timed gain write unconfirmed. Verify the edit before retrying.")
            }
            return try result.json()
        case "set_playback_speed":
            if !a["rate"].isNull, a["action"].isNull {
                return try await rpc("playback.setRate", ["rate": a["rate"]]).json()
            }
            guard a["rate"].isNull, ["faster", "slower", "stop"].contains(a["action"].text) else {
                throw ToolFailure("Provide either a playback rate or a shuttle action (faster, slower, stop).")
            }
            return try await rpc("playback.shuttle", ["direction": a["action"]]).json()
        case "verify_action":
            let state: Value
            do { state = try await rpc("timeline.getDetailedState") }
            catch { state = try await rpc("timeline.getState") }
            let result: Value = ["playhead_seconds": state["playheadTime"]["seconds"],
                                 "item_count": state["itemCount"], "selected_count": state["selectedCount"],
                                 "sequence_name": state["sequenceName"], "description": a["description"],
                                 "timestamp": .double(Date().timeIntervalSince1970)]
            return try result.json()
        case "list_handles", "manage_handles", "inspect_handle", "release_handle", "release_all_handles":
            let action = ["list_handles": "list", "inspect_handle": "inspect", "release_handle": "release",
                          "release_all_handles": "release_all"][name] ?? a["action"].text
            switch action {
            case "list": return try await rpc("object.list").json()
            case "release_all": return try await rpc("object.release", ["all": true]).json()
            case "inspect", "release":
                guard a["handle"].truthy else { throw ToolFailure("A handle is required.") }
                return try await rpc(action == "inspect" ? "object.get" : "object.release", ["handle": a["handle"]]).json()
            default: throw ToolFailure("Expected list, inspect, release, or release_all.")
            }
        case "generate_fcpxml": return try TimelineXML.generate(a)
        case "import_fcpxml", "export_xml", "export_otio", "import_otio", "flexmusic_render_to_file":
            return try await TimelineExchange(bridge: bridge).run(name, a)
        case "batch_timeline_actions": return try await batchActions(a)
        case "batch_apply_effect", "batch_color_correct": return try await batchEffects(name, a)
        case "trim_clips_to_beats", "sync_clips_to_song_beats", "build_song_cut", "assemble_random_clips_to_song_beats":
            return try await songEdit(name, a)
        case "import_srt_as_markers":
            let markers = TimelineXML.subtitleMarkers(a["srt_content"].text)
            guard !markers.isEmpty else { throw ToolFailure("No valid SRT entries found") }
            let result = try await rpc("timeline.addMarkers", ["markers": .array(markers)])
            return "Imported \(result["applied"].intValue ?? 0)/\(markers.count) markers from SRT"
        case "ai_command": return try await aiCommand(a["query"].text)
        case "detect_beats", "analyze_song_structure", "beat_sync_blade", "song_structure_blocks", "song_structure_sections":
            return try await AudioWorkflows(bridge: bridge).run(name, a)
        case "debug_set_config":
            let text = a["value"].text
            let value: Value
            switch text.lowercased() {
            case "true", "yes", "1": value = true
            case "false", "no", "0": value = false
            default: value = Int(text).map(Value.int) ?? .string(text)
            }
            return try await rpc("debug.setConfig", ["key": a["key"], "value": value]).json()
        case "import_media":
            var paths = a["paths"].list.filter(\.truthy)
            if a["path"].truthy { paths.append(a["path"]) }
            guard !paths.isEmpty else { throw ToolFailure("Provide paths or a path to import.") }
            var p: [String: Value] = ["paths": .array(paths), "manageFileType": a["manage_file_type"]]
            for key in ["library", "event"] where a[key].truthy { p[key] = a[key] }
            return try await rpc("media.importFile", p).json()
        default: throw ToolFailure("Unknown editing tool '\(name)'.")
        }
    }

    /// Wait here for a transcription, caption or import job, so a client needs one call
    /// instead of a series of status checks. The bridge stays free between checks.
    private func settledResult(_ request: BridgeRequest, within seconds: Double) async throws -> Value {
        guard Self.waitable.contains(request.method) else { return try await bridge.call(request) }
        guard (0...Self.longestWait).contains(seconds) else {
            throw ToolFailure("wait_seconds must be between 0 and \(Int(Self.longestWait)).")
        }
        let deadline = ContinuousClock.now + .seconds(seconds)
        var result = try await bridge.call(request)
        while result.isJobRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: min(pollInterval, deadline - ContinuousClock.now))
            result = try await bridge.call(request)
        }
        return result
    }

    func rpc(_ method: String, _ params: [String: Value] = [:]) async throws -> Value {
        try await bridge.call(BridgeRequest(method, params))
    }

    private func batchActions(_ a: Arguments) async throws -> String {
        guard a.values.count == 1, let source = a["actions"].stringValue,
              let entries = try a["actions"].decodedJSON().arrayValue else {
            throw ToolFailure("Expected an array of actions.")
        }
        // Foundation collapses duplicate keys. In valid JSON each colon
        // outside a string represents one member, including escaped keys.
        var quoted = false, escaped = false, members = 0
        for byte in source.utf8 {
            if escaped { escaped = false }
            else if quoted && byte == 92 { escaped = true }
            else if byte == 34 { quoted.toggle() }
            else if !quoted && byte == 58 { members += 1 }
        }
        func count(_ value: Value) -> Int {
            switch value {
            case .object(let fields): fields.values.reduce(fields.count) { $0 + count($1) }
            case .array(let items): items.reduce(0) { $0 + count($1) }
            default: 0
            }
        }
        guard !quoted && members == count(.array(entries)) else { throw ToolFailure("Duplicate batch field.") }
        return try await guardedActions(entries)
    }

    /// Normalize and bound the entire plan before the first edit. Only the
    /// bridge can keep selection, timing and project identity across actions.
    func guardedActions(_ entries: [Value], token: Value? = nil) async throws -> String {
        var actions: [Value] = []
        var repetitions = 0
        var wait = 0.0
        func append(_ items: [Value], depth: Int = 0) throws {
            guard (1...1000).contains(items.count), depth <= 12 else {
                throw ToolFailure("Expected a nonempty bounded array of actions.")
            }
            for entry in items {
                guard let type = (entry.fields["type"] ?? "timeline").stringValue,
                      let count = (entry.fields["repeat"] ?? 1).intValue, (1...10000).contains(count) else {
                    throw ToolFailure("Invalid action type or repeat.")
                }
                var allowed: Set<String> = ["type", "repeat"]
                switch type {
                case "repeat_pattern": allowed = ["type", "count", "actions"]
                case "timeline", "playback":
                    allowed.insert("action")
                    if type == "timeline" && entry["action"].isDefaultTransition { allowed.insert("freezeExtend") }
                case "wait", "seek": allowed.insert("seconds")
                case "effect", "transition":
                    allowed.insert(entry.fields["name"] == nil ? "effectID" : "name")
                    if type == "transition" { allowed.insert("freezeExtend") }
                default: throw ToolFailure("Unknown action type '\(type)'.")
                }
                guard allowed.isSuperset(of: entry.fields.keys) else { throw ToolFailure("Unexpected field in \(type) action.") }
                if type == "repeat_pattern" {
                    guard count == 1, let times = (entry.fields["count"] ?? 1).intValue, (1...1000).contains(times) else {
                        throw ToolFailure("Invalid pattern count.")
                    }
                    for _ in 0..<times { try append(entry["actions"].list, depth: depth + 1) }
                    continue
                }
                repetitions += count
                guard repetitions <= 10000, actions.count < 1000 else { throw ToolFailure("Too many actions or repetitions.") }
                var parameters: [String: Value] = ["type": .string(type)]
                switch type {
                case "timeline", "playback":
                    guard let name = entry["action"].stringValue, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw ToolFailure("Missing action name.")
                    }
                    parameters["action"] = .string(name)
                    parameters["repeat"] = .int(count)
                case "seek", "wait":
                    let seconds = entry.fields["seconds"] ?? (type == "wait" ? 0.5 : .null)
                    guard seconds.isFiniteNumber, type == "wait" ? seconds.number >= 0 : count == 1 else {
                        throw ToolFailure("Invalid action time.")
                    }
                    if type == "wait" {
                        wait += seconds.number * Double(count)
                        guard wait <= 10 else { throw ToolFailure("Waits cannot exceed ten seconds.") }
                        if count > 1 { parameters["repeat"] = .int(count) }
                    }
                    parameters["seconds"] = seconds
                case "effect", "transition":
                    let key = entry.fields["name"] == nil ? "effectID" : "name"
                    guard count == 1, let name = entry[key].stringValue,
                          !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw ToolFailure("Provide exactly one effect or transition name or ID.")
                    }
                    parameters[key] = .string(name)
                default: throw ToolFailure("Unknown action type '\(type)'.")
                }
                if entry.isTransitionStep, let freeze = entry.fields["freezeExtend"] {
                    guard freeze == true || freeze == false else { throw ToolFailure("freezeExtend must be a Boolean.") }
                    parameters["freezeExtend"] = freeze
                }
                actions.append(.object(parameters))
            }
        }
        try append(entries)
        var params: [String: Value] = ["actions": .array(actions)]
        params["expectedPlanToken"] = token
        let result = try await rpc("timeline.batchActions", params)
        if actions.contains(where: \.isTransitionStep) { return try result.json() }
        let title = token == nil ? "Executed" : "AI executed"
        return (["\(title) \(actions.count) actions:"] + result["results"].list.map(\.text)).joined(separator: "\n")
    }

    private func batchEffects(_ name: String, _ a: Arguments) async throws -> String {
        let correction = name == "batch_color_correct"
        var p: [String: Value] = [:]
        if correction {
            let allowed = ["addColorBoard", "addColorWheels", "addColorCurves", "addColorAdjustment",
                           "addHueSaturation", "addEnhanceLightAndColor", "balanceColor", "matchColor"]
            guard allowed.contains(a["correction"].text) else { throw ToolFailure("Unknown color correction.") }
            p["action"] = a["correction"]
        } else {
            for key in ["name", "effectID"] where a[key].truthy { p[key] = a[key] }
            guard p.count == 1 else { throw ToolFailure("Provide exactly one effect name or effectID.") }
        }
        let count = a["clip_count"].intValue ?? 0
        guard (0...1000).contains(count) else { throw ToolFailure("clip_count must be between 0 and 1000.") }
        p["type"] = correction ? "timeline" : "effect"
        let response = try await rpc("timeline.batchActions", ["actions": [.object(p)], "clipCount": .int(count)])
        var result = response.fields
        result["applied"] = response["count"]
        result["total"] = response["count"]
        result["errors"] = 0
        if correction { result["correction"] = a["correction"] }
        return try Value.object(result).json()
    }

    private func songEdit(_ name: String, _ a: Arguments) async throws -> String {
        var p: [String: Value] = ["dryRun": a["dry_run"], "randomSeed": a["random_seed"]]
        func copy(_ fields: [(String, String)], optional: Bool = false) {
            for (input, rpc) in fields where !optional || a[input].truthy { p[rpc] = a[input] }
        }
        func json(_ key: String, as field: String, array: Bool) throws {
            guard a[key].truthy else { return }
            let value = try a[key].decodedJSON()
            guard array ? value.arrayValue != nil : value.objectValue != nil else { throw ToolFailure("Invalid JSON type for \(key).") }
            if value.truthy { p[field] = value }
        }
        if name == "trim_clips_to_beats" || name == "sync_clips_to_song_beats" {
            copy([("random_min_step", "randomMinStep"), ("random_max_step", "randomMaxStep")])
            copy([("source_handle", "sourceHandle"), ("target_mode", "targetMode")], optional: true)
            for (key, target) in [("min_trim_seconds", "minTrimSeconds"), ("min_result_duration", "minResultDuration")]
            where a[key].number > 0 { p[target] = a[key] }
            if name == "trim_clips_to_beats" {
                p["grid"] = a["grid"]; p["randomize"] = a["randomize"]
                try json("target_handles", as: "targetHandles", array: true)
            } else {
                p["grid"] = a["mode"]
                p["randomize"] = .bool(["random", "random_half", "random_half_beat", "random_quarter", "random_quarter_beat"].contains(a["mode"].text))
                if a["overlay_only"].truthy { p["targetMode"] = "overlay" }
            }
            return try await rpc("timeline.trimClipsToBeats", p).json()
        }
        copy([("project_name", "projectName"), ("allow_clip_reuse", "allowClipReuse"), ("include_audio", "includeAudio"),
              ("build_mode", "buildMode"), ("target_current_timeline", "targetCurrentTimeline")])
        copy([("event_name", "eventName"), ("source_handle", "sourceHandle"), ("source_project_name", "sourceProjectName"),
              ("clip_source_project_name", "clipSourceProjectName")], optional: true)
        if a["max_segments"].number > 0 { p["maxSegments"] = a["max_segments"] }
        try json("clip_handles", as: "clipHandles", array: true)
        if name == "build_song_cut" {
            p["grid"] = "half_beat"; p["segmentMinStep"] = 1; p["segmentMaxStep"] = 4
            switch a["pace"].text.lowercased() {
            case "natural": p["stepWeights"] = ["1": 1, "2": 8, "4": 3]
            case "medium": p["segmentMinStep"] = 2
            case "fast": p["segmentMaxStep"] = 2; p["stepWeights"] = ["1": 1, "2": 4]
            case "aggressive": p["grid"] = "quarter_beat"
            default: throw ToolFailure("Expected natural, medium, fast, or aggressive pacing.")
            }
        } else {
            copy([("grid", "grid"), ("segment_min_step", "segmentMinStep"), ("segment_max_step", "segmentMaxStep")])
            try json("step_weights", as: "stepWeights", array: false)
        }
        return try await rpc("timeline.assembleRandomClipsToBeats", p).json()
    }
}
