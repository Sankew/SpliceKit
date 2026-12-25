import Darwin
import Foundation
import MCP

struct ToolFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct BridgeRequest {
    let method: String
    let parameters: [String: Value]

    init(_ method: String, _ parameters: [String: Value] = [:]) {
        self.method = method
        self.parameters = parameters
    }
}

/// The bridge owns connection-scoped subscriptions and object handles. Serialize
/// requests so simultaneous MCP calls cannot consume one another's replies.
actor Bridge {
    private var socket: Int32 = -1
    private var sequence = 0
    private var buffered = Data()

    init(connectedSocket: Int32 = -1) { socket = connectedSocket }

    deinit { if socket >= 0 { Darwin.close(socket) } }

    private func connect() throws {
        guard socket == -1 else { return }
        socket = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard socket >= 0 else { throw ToolFailure(String(cString: strerror(errno))) }
        var yes: Int32 = 1
        var timeout = timeval(tv_sec: 30, tv_usec: 0)
        guard setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0,
              setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0
        else { throw ToolFailure(String(cString: strerror(errno))) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(9876).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let length = socklen_t(MemoryLayout.size(ofValue: address))
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(socket, $0, length) }
        }
        guard status == 0 else {
            throw ToolFailure("Cannot connect to SpliceKit on 127.0.0.1:9876. Open the patched Final Cut Pro and try again.")
        }
    }

    // No suspension between the probe and the request. A disconnected bridge
    // cannot carry capabilities or a pending mutation over to a new connection.
    func guardedCall(_ request: BridgeRequest, requiring keys: [String]) throws -> Value {
        let version = try call(BridgeRequest("system.version"))
        guard !version.rejectsEdit, keys.allSatisfy({ version["capabilities"][$0] == true }) else {
            throw ToolFailure("Update the SpliceKit bridge before \(request.method). Requires \(keys.joined(separator: ", ")).")
        }
        return try exchange(request)
    }

    func importProject(_ request: BridgeRequest, collection: Bool) throws -> (Value, Bool) {
        let version = try call(BridgeRequest("system.version"))
        let caps = version["capabilities"]
        let verified = caps["fcpxmlImportDestinationVerified"] == true
        guard !version.rejectsEdit, caps["fcpxmlImportAcknowledgement"] == true,
              caps["fcpxmlProjectReceiptVerified"] == true, !collection || verified else {
            throw ToolFailure("Update the SpliceKit bridge before importing these projects.")
        }
        return (try exchange(request), verified)
    }

    func exportIfSupported(_ request: BridgeRequest, requiring keys: [String]) throws -> Value? {
        let version = try call(BridgeRequest("system.version"))
        guard !version.rejectsEdit else { throw ToolFailure("Cannot verify export support.") }
        guard keys.allSatisfy({ version["capabilities"][$0] == true }) else { return nil }
        return try call(request)
    }

    func call(_ request: BridgeRequest) throws -> Value {
        if request.method == "scene.detect" {
            guard let threshold = request.parameters["threshold"], threshold.isFiniteNumber, (0...1).contains(threshold.number),
                  let sample = request.parameters["sampleInterval"], sample.isFiniteNumber, sample.number > 0 else {
                throw ToolFailure("Expected threshold between 0 and 1 and a positive sample interval.")
            }
        }
        if request.needsGuardedTimeline {
            let keys = request.needsCurrentActions ? ["guardedTimelineActions", "guardedTimelineActionsV2"] : ["guardedTimelineActions"]
            return try guardedCall(request, requiring: keys)
        }
        if request.isTranscriptEdit {
            guard let revision = request.parameters["expectedRevision"]?.stringValue,
                  !revision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ToolFailure("Pass expected_revision from the transcript or search result you reviewed.")
            }
            return try guardedCall(request, requiring: ["transcriptRevision"])
        }
        return try exchange(request)
    }

    private func exchange(_ request: BridgeRequest) throws -> Value {
        // A cancelled workflow may have been queued behind another request.
        try Task.checkCancellation()
        do {
            try connect()
            sequence += 1
            let envelope: Value = ["jsonrpc": "2.0", "id": .int(sequence),
                                   "method": .string(request.method), "params": .object(request.parameters)]
            var bytes = try JSONEncoder().encode(envelope)
            bytes.append(10)
            try bytes.withUnsafeBytes { buffer in
                var sent = 0
                while sent < buffer.count {
                    let count = Darwin.send(socket, buffer.baseAddress!.advanced(by: sent), buffer.count - sent, 0)
                    if count == -1 && errno == EINTR { continue }
                    guard count > 0 else { throw ToolFailure("The bridge connection closed while sending the request.") }
                    sent += count
                }
            }
            var searchStart = buffered.startIndex
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                if let newline = buffered[searchStart...].firstIndex(of: 10) {
                    let line = buffered[..<newline]
                    buffered.removeSubrange(...newline)
                    searchStart = buffered.startIndex
                    let message = try JSONDecoder().decode(Value.self, from: line)
                    guard message.objectValue?["id"]?.intValue == sequence else { continue }
                    if let error = message.objectValue?["error"] {
                        let message = error.objectValue?["message"]?.stringValue ?? error.description
                        if !error["data"].isNull {
                            throw RPCFailure(message: "\(message)\n\(try error["data"].json())")
                        }
                        throw RPCFailure(message: message)
                    }
                    guard var result = message.objectValue?["result"] else { throw ToolFailure("Missing bridge result.") }
                    // Older provisional share replies copied the pre-queue skipped list.
                    if request.method == "timeline.batchExport", result["uncertain"] == true,
                       result.fields["attemptedIndices"] == nil, let index = result["attemptedIndex"].intValue,
                       result["skippedIndices"].list.contains(.int(index)) {
                        var fields = result.fields
                        fields["attemptedIndices"] = .array(result["completedIndices"].list + [.int(index)])
                        fields["uncertainIndices"] = [.int(index)]
                        fields["skippedIndices"] = .array(result["skippedIndices"].list.filter { $0 != .int(index) })
                        result = .object(fields)
                    }
                    if request.method == "timeline.batchExport", let submitted = result["exported"].intValue, submitted > 0,
                       result["queueConfirmed"] != true || result["clips"].list.contains(where: {
                           $0["status"] == "queued" && $0["queueConfirmed"] != true
                       }) {
                        throw RPCFailure(message: "\(submitted) submitted and unconfirmed. Check Final Cut Pro before retrying. \(try result.json())")
                    }
                    if request.isTranscriptEdit || request.defaultTransition || ["timeline.batchActions", "transitions.apply"].contains(request.method),
                       result["status"] != "ok" || result.rejectsEdit || !request.confirms(result) {
                        throw RPCFailure(message: try result.json())
                    }
                    if ["command.ai", "command.aiGemma"].contains(request.method), result.rejectsEdit {
                        throw RPCFailure(message: try result.json())
                    }
                    if ["timeline.bladeAtTimes", "timeline.addMarkers", "timeline.batchExport", "fcpxml.import"].contains(request.method),
                       result.rejectsEdit {
                        throw RPCFailure(message: try result.json())
                    }
                    if let error = result.objectValue?["error"], !error.isNull {
                        let detail = result.fields.count == 1 ? error.stringValue : nil
                        throw RPCFailure(message: try detail ?? result.json())
                    }
                    if result["status"] == "failed" {
                        throw RPCFailure(message: result["message"].stringValue ?? "Bridge request failed.")
                    }
                    if result["status"] == "partial" || result["status"] == "error" || result["ok"] == false ||
                        !request.confirms(result) {
                        throw RPCFailure(message: "Unconfirmed or incomplete \(request.method): \(try result.json())")
                    }
                    return result
                }
                searchStart = buffered.endIndex
                let count = chunk.withUnsafeMutableBytes { Darwin.recv(socket, $0.baseAddress, $0.count, 0) }
                if count == -1 && errno == EINTR { continue }
                guard count > 0 else { throw ToolFailure("The bridge connection closed or timed out before replying.") }
                buffered.append(contentsOf: chunk.prefix(count))
            }
        } catch let error as RPCFailure {
            throw ToolFailure(error.message)
        } catch {
            if socket >= 0 { Darwin.close(socket) }
            socket = -1
            buffered.removeAll()
            // A write may already have taken effect. Reconnect on the next call.
            throw error
        }
    }

    private struct RPCFailure: Error { let message: String }
}

extension Value {
    var isDefaultTransition: Bool { self == "addTransition" || self == "addTransitionToAll" }

    var isTransitionStep: Bool { self["type"] == "transition" || self["action"].isDefaultTransition }

    var rejectsEdit: Bool {
        !self["error"].isNull || ["failed", "error", "partial", "cancelled", "canceled"].contains(self["status"].text) ||
            ["warning", "lastError", "partial", "uncertain", "cancelled", "canceled", "failed"].contains { self[$0].truthy } ||
            ["ok", "success", "confirmed"].contains { fields[$0] != nil && self[$0] != true } ||
            !self["failedIndex"].isNull || !self["failedRepetition"].isNull
    }

    /// Whether a transcript, caption or URL import state is still changing.
    var isJobRunning: Bool {
        ["transcribing", "generating"].contains(self["status"].text) ||
            ["queued", "resolving", "downloading", "normalizing", "importing", "inserting"].contains(self["state"].text)
    }

    var isFiniteNumber: Bool {
        (intValue != nil || doubleValue != nil) && number.isFinite
    }

    func confirmsAttempts(_ count: Int) -> Bool {
        if fields["attemptedIndices"] == nil && fields["uncertainIndices"] == nil { return true }
        guard self["uncertainIndices"].arrayValue == [], let attempted = self["attemptedIndices"].arrayValue,
              attempted.count == count else { return false }
        return attempted.compactMap(\.intValue).sorted() == Array(0..<count)
    }
}

private extension BridgeRequest {
    var defaultTransition: Bool {
        method == "timeline.action" && parameters["dry_run"] != true && parameters["action"]?.isDefaultTransition == true
    }

    var needsGuardedTimeline: Bool {
        switch method {
        case "timeline.batchActions", "timeline.addMarkers", "timeline.bladeAtTimes", "timeline.captureBladeTarget",
             "command.ai", "command.aiGemma", "transitions.apply": return true
        case "timeline.action": return defaultTransition || (parameters["action"] == "selectClipAtPlayhead" && parameters["dry_run"] != true)
        case "scene.detect": return parameters["threshold"]?.number == 0 || parameters["expectedPlanToken"] != nil
        default: return false
        }
    }

    var needsCurrentActions: Bool {
        if defaultTransition || ["command.ai", "command.aiGemma", "transitions.apply", "timeline.captureBladeTarget"].contains(method) ||
            parameters["expectedPlanToken"] != nil || parameters["expectedRevision"] != nil { return true }
        // V1 can act on a selection left behind by navigation.
        var moved = false
        for entry in parameters["actions"]?.list ?? [] {
            let type = entry["type"].stringValue ?? "timeline"
            let action = entry["action"].text
            if entry.isTransitionStep { return true }
            if type == "seek" || type == "playback" ||
                ["blade", "nextEdit", "previousEdit", "nextMarker", "previousMarker", "nextKeyframe", "previousKeyframe"].contains(action) {
                moved = true
            } else if moved && type != "wait" && !["selectClipAtPlayhead", "addMarker", "addTodoMarker", "addChapterMarker"].contains(action) {
                return true
            }
        }
        return false
    }

    private func confirmsTransition(_ receipt: Value, requested: Value) -> Bool {
        !receipt.rejectsEdit && receipt["freezeExtendRequested"] == requested &&
            (receipt["freezeExtended"] == false || (requested == true && receipt["freezeExtended"] == true)) &&
            !receipt["promptObserved"].truthy && receipt["rippleTrimmed"] == false && receipt["timingChanged"] == false &&
            receipt["durationBefore"].isFiniteNumber && receipt["durationAfter"].isFiniteNumber &&
            receipt["durationBefore"].number == receipt["durationAfter"].number
    }

    var isTranscriptEdit: Bool {
        ["transcript.deleteWords", "transcript.moveWords", "transcript.setSpeaker", "transcript.deleteSilences"].contains(method)
    }

    /// Validate a native result before any workflow can treat it as a prerequisite.
    func confirms(_ result: Value) -> Bool {
        switch method {
        case "transitions.apply":
            return confirmsTransition(result, requested: parameters["freezeExtend"] ?? true)
        case "timeline.batchActions":
            guard let actions = parameters["actions"]?.arrayValue, !actions.isEmpty, result["guarded"] == true,
                  let receipts = result["receipts"].arrayValue, let results = result["results"].arrayValue else { return false }
            let traversal = parameters["clipCount"]?.intValue
            let count = traversal == nil ? actions.count : result["count"].intValue ?? 0
            guard (1...1000).contains(count), traversal == nil || traversal == 0 || traversal == count,
                  result.confirmsAttempts(count), receipts.count == count, results.count == count, results.allSatisfy({ $0.stringValue != nil }),
                  result["executed"].intValue == count, result["skippedIndices"].arrayValue == [],
                  result["completedIndices"].arrayValue == (0..<count).map(Value.int) else { return false }
            for (index, receipt) in receipts.enumerated() {
                let step = actions[traversal == nil ? index : 0]
                let freeze = step.fields["freezeExtend"] ?? .bool(step["type"] == "transition")
                if step.isTransitionStep && !confirmsTransition(receipt, requested: freeze) {
                    return false
                }
                let expected = traversal == nil ? actions[index]["repeat"].intValue ?? 1 : 1
                guard !receipt.rejectsEdit, receipt["index"].intValue == index,
                      receipt["confirmed"] == true, receipt["uncertain"] == false,
                      receipt["attempted"].intValue == expected, receipt["completed"].intValue == expected else { return false }
            }
            return true
        case "transcript.deleteSilences":
            guard let count = result["totalSilences"].intValue, count >= 0 else { return false }
            return result["deletedCount"].intValue == count
        case "transcript.deleteWords", "transcript.moveWords", "transcript.setSpeaker":
            guard let count = parameters["count"]?.intValue, count > 0 else { return false }
            if method == "transcript.setSpeaker" {
                return ["speaker", "startIndex", "count"].allSatisfy { result.fields[$0] == parameters[$0] }
            }
            return result[method == "transcript.deleteWords" ? "deletedWords" : "movedWords"].intValue == count
        case "playback.seekToTime":
            let live = result["time"]["seconds"]
            let actual = result["actualTime"]
            guard let requested = parameters["seconds"], requested.isFiniteNumber else { return false }
            return result["status"] == "ok" && result["verified"] == true && result["seconds"].isFiniteNumber &&
                abs(result["seconds"].number - requested.number) <= 0.000001 &&
                actual.isFiniteNumber && live.isFiniteNumber && abs(actual.number - live.number) <= 0.000001
        case "timeline.action", "playback.action":
            if parameters["dry_run"] == true {
                return !result.rejectsEdit && result["status"] != "dispatched" &&
                    result["dry_run"] == true && result["would_fire"].boolValue != nil
            }
            if result["dry_run"] == true || result.rejectsEdit { return false }
            if defaultTransition { return confirmsTransition(result, requested: parameters["freezeExtend"] ?? false) }
            if needsGuardedTimeline { return result["status"] == "ok" && !result.rejectsEdit && result["verified"] == true }
            // The bridge can report the dispatched selector (e.g. gotoStart:) for an alias.
            return result["status"] == "ok" && !result["warning"].truthy && result["success"] != false
        case "command.execute":
            return !result.rejectsEdit && result["status"] != "dispatched"
        case "effects.apply":
            return result["status"] == "ok"
        case "timeline.setRange":
            return result["status"] == "ok" && !result["warning"].truthy && result["verified"] == true &&
                result["rangeStartSet"] == true && result["rangeEndSet"] == true &&
                result["startSeconds"].isFiniteNumber && result["endSeconds"].isFiniteNumber &&
                result["endSeconds"].number > result["startSeconds"].number
        case "scene.detect":
            guard !result.rejectsEdit, let changes = result["sceneChanges"].arrayValue,
                  result["count"].intValue == changes.count else { return false }
            if needsGuardedTimeline {
                guard result["status"] == "ok", let threshold = parameters["threshold"], result["threshold"].isFiniteNumber,
                      abs(result["threshold"].number - threshold.number) <= 0.000001 else { return false }
            }
            if parameters["action"] == "detect" { return changes.allSatisfy { $0["time"].isFiniteNumber } }
            guard result["status"] == "ok",
                  let detected = result["detectedCount"].intValue, let excluded = result["excludedCount"].intValue,
                  excluded >= 0, detected >= excluded, detected - excluded == changes.count,
                  result["count"].intValue == changes.count, result["applied"].intValue == changes.count else { return false }
            return changes.allSatisfy { $0["time"].isFiniteNumber && $0["timelineTime"].isFiniteNumber }
        case "timeline.bladeAtTimes", "timeline.addMarkers", "timeline.batchExport":
            let share = method == "timeline.batchExport"
            let marker = method == "timeline.addMarkers"
            let items = result[share ? "clips" : marker ? "markers" : "cuts"].list
            guard !result.rejectsEdit, result["status"] == (share ? "queued" : "ok"), result["failedIndex"].isNull,
                  !result["warning"].truthy, result["skippedIndices"].arrayValue == [],
                  let count = result[share ? "total" : "count"].intValue, count > 0, items.count == count,
                  share || parameters[marker ? "markers" : "times"]?.arrayValue?.count == count,
                  result[share ? "exported" : "applied"].intValue == count,
                  result.confirmsAttempts(count), result["completedIndices"].list.count == count,
                  result["completedIndices"].list.compactMap(\.intValue).sorted() == Array(0..<count) else { return false }
            return items.allSatisfy { item in
                !item.rejectsEdit && item["success"] == true &&
                    (share ? item["status"] == "queued" : item["timelineTime"].isFiniteNumber)
            }
        case "mixer.setVolume", "mixer.volumeBegin", "mixer.volumeEnd":
            return result["ok"] == true && !result["partial"].truthy && !result["warning"].truthy &&
                (method != "mixer.setVolume" || (result["volumeLinear"].isFiniteNumber && result["volumeDB"].isFiniteNumber))
        case "mixer.setAllVolumes":
            return result["ok"] == true && !result["partial"].truthy && !result["warning"].truthy &&
                result["results"].arrayValue?.count == parameters["volumes"]?.list.count &&
                result["results"].list.allSatisfy {
                    $0["ok"] == true && !$0["error"].truthy && !$0["warning"].truthy && $0["volumeDB"].isFiniteNumber
                }
        default:
            return true
        }
    }
}
