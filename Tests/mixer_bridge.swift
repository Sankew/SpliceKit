// No listening port, running editor or wall-clock delay. State, network
// callbacks and deadlines are all delivered explicitly on the mixer actor.
import Darwin
import Foundation
import Network

@MainActor
private final class Transport: MixerConnection {
    struct Sent {
        let id: Int
        let data: Data
        let complete: @MainActor @Sendable (NWError?) -> Void
        var request: [String: Any] { try! JSONSerialization.jsonObject(with: data) as! [String: Any] }
        var method: String { request["method"] as! String }
        var params: [String: Any] { request["params"] as! [String: Any] }
    }

    var state: (@MainActor @Sendable (NWConnection.State) -> Void)?
    var reader: (@MainActor @Sendable (Data?, Bool) -> Void)?
    var cancellations = 0
    var sendCount = 0
    private var sent: [Sent] = []
    private var waiter: CheckedContinuation<Sent, Never>?

    func start(_ update: @escaping @MainActor @Sendable (NWConnection.State) -> Void) {
        state = update
    }

    func receive(_ completion: @escaping @MainActor @Sendable (Data?, Bool) -> Void) {
        precondition(reader == nil, "more than one outstanding read")
        reader = completion
    }

    func send(_ data: Data, completion: @escaping @MainActor @Sendable (NWError?) -> Void) {
        precondition(data.last == 0x0A)
        let request = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        sendCount += 1
        let item = Sent(id: request["id"] as! Int, data: data, complete: completion)
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: item)
        } else {
            sent.append(item)
        }
    }

    func nextSend() async -> Sent {
        if !sent.isEmpty { return sent.removeFirst() }
        precondition(waiter == nil)
        return await withCheckedContinuation { waiter = $0 }
    }

    func deliver(_ string: String, ended: Bool = false) {
        let callback = reader!
        reader = nil
        callback(Data(string.utf8), ended)
    }

    func respond(_ sent: Sent, _ result: [String: Any], legacy: Bool = false, ended: Bool = false) {
        var reply: [String: Any] = legacy ? result : ["result": result]
        reply["id"] = sent.id
        let data = try! JSONSerialization.data(withJSONObject: reply)
        deliver(String(decoding: data, as: UTF8.self) + "\n", ended: ended)
    }

    func confirm(_ sent: Sent, db: Double? = nil) {
        var result: [String: Any] = ["ok": true, "gestureID": sent.params["gestureID"] as! String,
                                     "effectStackHandle": sent.params["effectStackHandle"] as! String]
        if let db {
            result["handle"] = sent.params["handle"]
            result["volumeDB"] = db
            result["volumeLinear"] = pow(10.0, db / 20)
        }
        respond(sent, result)
    }

    func cancel() {
        cancellations += 1
        state?(.cancelled)
    }
}

@MainActor
private final class Fixture {
    final class Deadline {
        let seconds: Int
        let fire: SpliceKitBridge.Timeout
        var cancelled = false

        init(_ seconds: Int, _ fire: @escaping SpliceKitBridge.Timeout) {
            self.seconds = seconds
            self.fire = fire
        }
    }

    var connections: [Transport] = []
    var deadlines: [Deadline] = []
    lazy var client = SpliceKitBridge(makeConnection: { [unowned self] in
        let connection = Transport()
        self.connections.append(connection)
        return connection
    }, schedule: { [unowned self] seconds, action in
        let deadline = Deadline(seconds, action)
        self.deadlines.append(deadline)
        return { deadline.cancelled = true }
    })

    func connect() -> Transport {
        client.connect()
        let transport = connections.last!
        transport.state?(.ready)
        precondition(client.isConnected)
        return transport
    }

    func request() -> Task<Int, Error> {
        Task { @MainActor [client = self.client] in
            let response = try await client.call("mixer.getState")
            return response["value"] as? Int ?? -1
        }
    }
}

@main
@MainActor
private struct MixerBridgeTests {
    typealias Failure = SpliceKitBridge.BridgeError

    static func failure(_ request: Task<Int, Error>) async -> Error {
        do {
            _ = try await request.value
            fatalError("Expected failure")
        } catch {
            return error
        }
    }

    static func bridgeFailure(_ request: Task<Int, Error>) async -> Failure {
        let error = await failure(request)
        guard let failure = error as? Failure else { fatalError("Unexpected error: \(error)") }
        return failure
    }

    static func strip(_ role: String = "Music") -> [String: Any] {
        ["index": 0, "name": "Take", "lane": -1, "playing": true,
         "role": role, "roleUIDs": ["uid-" + role], "clipHandle": "clip",
         "effectStackHandle": "video", "audioEffectStackHandle": "audio",
         "volumeChannelHandle": "level", "volumeAvailable": true, "volumeDB": 0.0, "volumeLinear": 1.0,
         "soloed": false, "soloMuted": false, "muted": false, "muteMixed": false]
    }

    static func state(_ project: String = "A", session: String = "host", strips: [[String: Any]]? = nil) -> [String: Any] {
        let bank = strips ?? [strip()]
        return ["sessionID": session, "sequenceHandle": project, "playheadSeconds": 3.5, "frameRate": 24.0,
                "isPlaying": true, "count": bank.count, "faders": bank]
    }

    static func poll(_ model: MixerModel, _ socket: Transport, _ response: [String: Any],
                     legacy: Bool = false, ended: Bool = false) async {
        let task = Task { await model.poll() }
        let request = await socket.nextSend()
        precondition(request.method == "mixer.getState" && request.params["maxFaders"] as? Int == 10)
        let count = socket.sendCount
        await model.poll()
        precondition(socket.sendCount == count, "overlapping poll")
        socket.respond(request, response, legacy: legacy, ended: ended)
        await task.value
    }

    static func checkMixerModel() async {
        let f = Fixture()
        let socket = f.connect()
        let model = MixerModel(bridge: f.client)
        for legacy in [false, true] {
            for invalid in [-1, 10, 99, true, 0.5, "0"] as [Any] {
                await poll(model, socket, state())
                let old = model.faders[0]
                var bad = strip("Effects")
                bad["index"] = invalid
                await poll(model, socket, state(strips: [strip(), bad]), legacy: legacy)
                precondition(model.lastError != nil && !model.faders.contains(where: { $0.isActive }))
                precondition(model.beginVolumeChange(old) == nil && model.playheadSeconds == 0)
            }
        }
        var missingChannel = strip()
        missingChannel.removeValue(forKey: "volumeChannelHandle")
        var badRange = strip()
        badRange["minDB"] = 20
        var numericFlag = strip()
        numericFlag["volumeAvailable"] = 1
        var missingProject = state()
        missingProject.removeValue(forKey: "sequenceHandle")
        let malformed: [[String: Any]] = [[:], ["error": "No timeline"], ["faders": [strip()]], missingProject,
                                          state(strips: [strip(), strip("Effects")]), state(strips: [missingChannel]),
                                          state(strips: [badRange]), state(strips: [numericFlag])]
        for bad in malformed {
            await poll(model, socket, state())
            await poll(model, socket, bad)
            precondition(!model.faders[0].isActive && !model.isTransportPlaying && model.lastError != nil)
        }
        print("PASS malformed current and legacy banks, nested error, invalid bounds and duplicate strips disable controls")

        var noGain = strip()
        noGain["volumeAvailable"] = false
        noGain.removeValue(forKey: "volumeChannelHandle")
        noGain.removeValue(forKey: "volumeDB")
        noGain.removeValue(forKey: "volumeLinear")
        await poll(model, socket, state(strips: [noGain]))
        precondition(model.faders[0].isActive && !model.faders[0].canSetVolume)
        precondition(model.beginVolumeChange(model.faders[0]) == nil)
        await poll(model, socket, state())
        let original = model.faders[0]
        let id = model.beginVolumeChange(original)!
        model.setVolume(id, db: -12)
        model.setVolume(id, db: -6)
        let begin = await socket.nextSend()
        precondition(begin.method == "mixer.volumeBegin" && begin.params["effectStackHandle"] as? String == "audio")
        precondition(begin.params["sessionID"] as? String == "host" && begin.params["sequenceHandle"] as? String == "A")
        precondition(begin.params["clipHandle"] as? String == "clip" && !model.faders[0].isDragging)
        let count = socket.sendCount
        model.endVolumeChange(id)
        precondition(socket.sendCount == count)
        socket.confirm(begin)
        let write = await socket.nextSend()
        precondition(write.method == "mixer.setVolume" && write.params["handle"] as? String == "level")
        precondition(write.params["volumeDB"] as? Double == -6 && model.faders[0].isDragging)
        socket.confirm(write, db: -6)
        let end = await socket.nextSend()
        precondition(end.method == "mixer.volumeEnd" && end.params["gestureID"] as? String == id.uuidString)
        socket.confirm(end)
        await model.editTask?.value
        precondition(!model.faders[0].isDragging && model.faders[0].volumeDB == -6)
        precondition(socket.sendCount == count + 2)
        print("PASS a quick drag waits for Begin, sends the final value and closes the matching audio action")

        let ride = model.beginVolumeChange(model.faders[0])!
        model.setVolume(ride, db: -10)
        let startRide = await socket.nextSend()
        socket.confirm(startRide)
        let firstValue = await socket.nextSend()
        model.setVolume(ride, db: -8)
        model.setVolume(ride, db: -4)
        model.endVolumeChange(ride)
        socket.confirm(firstValue, db: -10)
        let finalValue = await socket.nextSend()
        precondition(finalValue.method == "mixer.setVolume" && finalValue.params["volumeDB"] as? Double == -4)
        socket.confirm(finalValue, db: -4)
        let finishRide = await socket.nextSend()
        precondition(finishRide.method == "mixer.volumeEnd")
        socket.confirm(finishRide)
        await model.editTask?.value
        precondition(model.faders[0].volumeDB == -4 && !model.faders[0].isDragging)
        print("PASS a held drag coalesces changes during an in-flight write and drains before End")

        let held = model.beginVolumeChange(model.faders[0])!
        let accepted = await socket.nextSend()
        socket.confirm(accepted)
        await model.editTask?.value
        await poll(model, socket, state())
        precondition(model.faders[0].isDragging)
        await poll(model, socket, state("B"))
        precondition(!model.faders[0].isDragging && model.faders[0].target?.sequenceHandle == "B")
        let projectB = model.faders[0]
        await poll(model, socket, state("B", strips: [strip("Dialogue")]))
        let newCount = socket.sendCount
        model.setVolume(held, db: -30)
        model.endVolumeChange(held)
        await model.toggleSolo(original)
        await model.toggleMute(projectB)
        precondition(model.beginVolumeChange(projectB) == nil && socket.sendCount == newCount)
        let dialogue = model.faders[0]
        let toggle = Task { await model.toggleMute(dialogue) }
        let mute = await socket.nextSend()
        precondition(mute.method == "mixer.setMute" && mute.params["role"] as? String == "Dialogue")
        precondition(mute.params["roleUIDs"] as? [String] == ["uid-Dialogue"])
        precondition(mute.params["index"] as? Int == 0 && mute.params["sequenceHandle"] as? String == "B")
        socket.respond(mute, ["ok": true, "index": 0, "role": "Dialogue", "muted": true])
        let refresh = await socket.nextSend()
        var muted = strip("Dialogue")
        muted["muted"] = true
        socket.respond(refresh, state("B", strips: [muted]))
        await toggle.value
        precondition(model.faders[0].isMuted)
        print("PASS project change during a drag and a different role at index zero reject stale UI callbacks")

        let stale = model.beginVolumeChange(model.faders[0])!
        model.setVolume(stale, db: -12)
        let pending = await socket.nextSend()
        let oldTask = model.editTask
        await poll(model, socket, state("B", session: "next", strips: [muted]))
        let changed = socket.sendCount
        socket.confirm(pending)
        await oldTask?.value
        precondition(socket.sendCount == changed && !model.faders[0].isDragging)
        let old = model.faders[0]
        let oldReader = socket.reader!
        f.client.disconnect()
        precondition(!model.isConnected && !model.faders[0].isActive)
        let next = f.connect()
        await poll(model, next, state("B", session: "next", strips: [muted]))
        oldReader(nil, true)
        precondition(model.beginVolumeChange(old) == nil && model.faders[0].isActive)
        await poll(model, next, state(), ended: true)
        precondition(!model.faders[0].isActive && !model.isConnected)
        print("PASS session changes, delayed Begin, reconnect and final data with EOF cannot revive old controls")
    }

    static func checkMixerTargetChanges() async {
        let f = Fixture()
        let socket = f.connect()
        let model = MixerModel(bridge: f.client)
        await poll(model, socket, state())
        let old = model.faders[0]
        let held = model.beginVolumeChange(old)!
        let begin = await socket.nextSend()
        precondition(begin.method == "mixer.volumeBegin" && begin.params["lane"] as? Int == -1)
        socket.confirm(begin)
        await model.editTask?.value
        precondition(model.faders[0].isDragging)
        var moved = strip()
        moved["lane"] = -2
        await poll(model, socket, state(strips: [moved]))
        let updated = model.faders[0]
        precondition(updated.bindingID != old.bindingID && updated.lane == -2 && !updated.isDragging)
        let sent = socket.sendCount
        model.setVolume(held, db: -16)
        model.endVolumeChange(held)
        await model.toggleMute(old)
        precondition(model.beginVolumeChange(old) == nil && socket.sendCount == sent)
        print("PASS a lane change invalidates the old drag even with the same clip and channel handles")

        var ambiguous = moved
        ambiguous["targetAmbiguous"] = true
        ambiguous["playing"] = false
        ambiguous["volumeAvailable"] = false
        ambiguous["name"] = ""
        for field in ["clipHandle", "audioEffectStackHandle", "effectStackHandle", "volumeChannelHandle",
                      "volumeDB", "volumeLinear"] { ambiguous.removeValue(forKey: field) }
        await poll(model, socket, state(strips: [ambiguous]))
        let disabled = model.faders[0]
        precondition(disabled.targetAmbiguous && !disabled.isActive && !disabled.canSetVolume && model.lastError == nil)
        precondition(model.beginVolumeChange(updated) == nil && model.beginVolumeChange(disabled) == nil)
        for field in ["clipHandle", "audioEffectStackHandle", "effectStackHandle", "volumeChannelHandle"] {
            var conflict = ambiguous
            conflict[field] = moved[field]
            await poll(model, socket, state(strips: [conflict]))
            precondition(!model.faders[0].isActive && model.lastError != nil)
        }
        moved["targetAmbiguous"] = false
        await poll(model, socket, state(strips: [moved]))
        precondition(model.faders[0].canSetVolume && !model.faders[0].targetAmbiguous)
        precondition(model.faders[0].bindingID != updated.bindingID && model.beginVolumeChange(updated) == nil)
        print("PASS an ambiguous skim disables the strip, conflicting handles fail closed and recovery binds fresh controls")
    }

    static func checkDroppedEdits() async {
        for fault in ["refusedBegin", "missingOK", "droppedBegin", "refusedValue", "ignoredValue",
                      "droppedEnd", "failedPoll", "stop"] {
            let f = Fixture()
            let socket = f.connect()
            let model = MixerModel(bridge: f.client)
            await poll(model, socket, state())
            let id = model.beginVolumeChange(model.faders[0])!
            model.setVolume(id, db: -3)
            model.endVolumeChange(id)
            let begin = await socket.nextSend()
            let count = socket.sendCount
            switch fault {
            case "refusedBegin": socket.respond(begin, ["error": "Host refused Begin"])
            case "missingOK": socket.respond(begin, [:])
            case "droppedBegin": f.deadlines.last!.fire()
            case "stop": model.stop()
            case "failedPoll": await poll(model, socket, ["error": "No timeline"])
            default:
                socket.confirm(begin)
                let write = await socket.nextSend()
                if fault == "refusedValue" {
                    socket.respond(write, ["ok": false, "error": "Gain unconfirmed"])
                } else if fault == "ignoredValue" {
                    socket.confirm(write, db: 0)
                } else {
                    socket.confirm(write, db: -3)
                    let end = await socket.nextSend()
                    precondition(end.method == "mixer.volumeEnd")
                    f.deadlines.last!.fire()
                }
            }
            await model.editTask?.value
            precondition(!model.faders[0].isDragging && !model.faders[0].isActive)
            precondition(!f.client.isConnected && socket.cancellations == 1)
            let expected = (fault.hasSuffix("Value") || fault == "failedPoll") ? 1 : fault == "droppedEnd" ? 2 : 0
            precondition(socket.sendCount == count + expected)
            let next = f.connect()
            await poll(model, next, state())
            model.setVolume(id, db: 0)
            model.endVolumeChange(id)
            precondition(next.sendCount == 1 && model.faders[0].canSetVolume && model.lastError != nil)
        }
        print("PASS dropped Begin and End, failed writes, missing acknowledgement and stop never replay a gesture")
    }

    static func main() async throws {
        alarm(30) // Bound the runner even if a regression strands a continuation.
        let f = Fixture()
        let bridge = f.client
        bridge.connect()
        bridge.connect()
        precondition(f.connections.count == 1 && !bridge.isConnected)
        let opening = f.connections[0]
        guard case .notConnected = await bridgeFailure(f.request()) else { fatalError() }
        precondition(f.deadlines[0].seconds == 5)
        f.deadlines[0].fire()
        let first = f.connect()
        opening.state?(.ready)
        first.state?(.ready)
        bridge.connect()
        f.deadlines[1].fire()
        precondition(opening.cancellations == 1 && f.connections.count == 2 && bridge.isConnected)
        print("PASS repeated connects, delayed ready and connection deadline")

        let a = f.request()
        let sentA = await first.nextSend()
        let b = f.request()
        let sentB = await first.nextSend()
        first.deliver("{\"method\":\"event\"}\n{\"id\":true,\"result\":{\"value\":99}}\n{\"id\":\(sentB.id),")
        first.deliver("\"result\":{\"value\":2}}\n{\"id\":\(sentA.id),\"result\":{\"value\":1}}\n")
        let valueA = try await a.value
        let valueB = try await b.value
        precondition(valueA == 1 && valueB == 2 && f.deadlines.allSatisfy { $0.cancelled })
        first.deliver("{\"id\":\(sentA.id),\"result\":{\"value\":999}}\n")
        sentA.complete(.posix(.EPIPE))
        f.deadlines.last!.fire()
        precondition(bridge.isConnected)
        print("PASS out-of-order fragmented replies, notifications and duplicate completions")

        let old = f.request()
        let oldSend = await first.nextSend()
        first.deliver("{\"incomplete\":")
        let oldReader = first.reader!
        bridge.disconnect()
        guard case .disconnected = await bridgeFailure(old) else { fatalError() }
        let second = f.connect()
        let fresh = f.request()
        let newSend = await second.nextSend()
        oldReader(Data("{\"id\":\(newSend.id),\"result\":{\"value\":99}}\n".utf8), true)
        first.state?(.failed(.posix(.ECONNRESET)))
        oldSend.complete(.posix(.EPIPE))
        second.deliver("{\"id\":\(newSend.id),\"result\":{\"value\":3}}\n")
        let freshValue = try await fresh.value
        precondition(freshValue == 3 && bridge.isConnected)
        print("PASS reconnect discards partial data and stale receive, state and send callbacks")

        let rpc = f.request()
        let rpcSend = await second.nextSend()
        second.deliver("{\"id\":\(rpcSend.id),\"error\":{\"code\":-32000,\"message\":\"No timeline\"}}\n")
        guard case .rpc(let code, let message) = await bridgeFailure(rpc) else { fatalError() }
        precondition(code == -32000 && message == "No timeline")
        let rejected = f.request()
        let bad = await second.nextSend()
        second.deliver("{\"id\":\(bad.id),\"result\":{\"ok\":false}}\n")
        guard case .rpc = await bridgeFailure(rejected) else { fatalError() }
        let malformed = f.request()
        let invalid = await second.nextSend()
        second.deliver("{\"id\":\(invalid.id),\"result\":null}\n")
        guard case .invalidResponse = await bridgeFailure(malformed) else { fatalError() }
        print("PASS RPC errors, rejected edits and invalid results throw")

        let cancelled = f.request()
        let cancelSend = await second.nextSend()
        cancelled.cancel()
        let cancellation = await failure(cancelled)
        precondition(cancellation is CancellationError && f.deadlines.last!.cancelled)
        second.deliver("{\"id\":\(cancelSend.id),\"result\":{}}\n")
        cancelSend.complete(.posix(.EPIPE))
        precondition(bridge.isConnected)
        print("PASS cancelled caller ignores delayed reply and send failure")

        let timed = f.request()
        let timedSend = await second.nextSend()
        let deadline = f.deadlines.last!
        precondition(deadline.seconds == 25)
        deadline.fire()
        guard case .timedOut = await bridgeFailure(timed) else { fatalError() }
        deadline.fire()
        timedSend.complete(.posix(.EPIPE))
        precondition(deadline.cancelled && !bridge.isConnected && second.cancellations == 1)
        print("PASS request timeout closes a stalled session once without replay")

        let third = f.connect()
        let failed = f.request()
        let failedSend = await third.nextSend()
        let other = f.request()
        _ = await third.nextSend()
        failedSend.complete(.posix(.EPIPE))
        let sendError = await failure(failed)
        precondition(sendError is NWError)
        guard case .disconnected = await bridgeFailure(other) else { fatalError() }
        precondition(!bridge.isConnected && third.cancellations == 1)
        print("PASS send failure settles all outstanding calls exactly once")

        let fourth = f.connect()
        let last = f.request()
        let lastSend = await fourth.nextSend()
        let unfinished = f.request()
        _ = await fourth.nextSend()
        fourth.deliver("{\"id\":\(lastSend.id),\"ok\":true,\"value\":4}\n", ended: true)
        let lastValue = try await last.value
        precondition(lastValue == 4)
        guard case .disconnected = await bridgeFailure(unfinished) else { fatalError() }
        precondition(!bridge.isConnected && f.deadlines.allSatisfy { $0.cancelled })
        print("PASS final legacy response is delivered before EOF fails outstanding calls")
        await checkMixerModel()
        await checkMixerTargetChanges()
        await checkDroppedEdits()
    }
}
