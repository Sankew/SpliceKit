import Combine
import CoreFoundation
import Foundation

/// Identity of one strip in a validated mixer.getState response.
struct MixerTarget: Equatable {
    let connection: UUID
    let sessionID, sequenceHandle, role, clipHandle: String
    let roleUIDs: [String]
    let index, lane: Int
    let stack, channel: String?

    var parameters: [String: Any] {
        ["sessionID": sessionID, "sequenceHandle": sequenceHandle, "clipHandle": clipHandle,
         "index": index, "lane": lane, "role": role, "roleUIDs": roleUIDs]
    }
}

struct FaderState: Identifiable {
    let id: Int
    var target: MixerTarget?
    // A control that disappeared and later returned is a fresh binding,
    // even if the host reused every handle.
    var bindingID = UUID()
    var clipName = ""
    var lane = 0
    var targetAmbiguous = false
    var volumeDB = -Double.infinity
    var volumeLinear = 0.0
    var role: String?
    var roleColorHex: String?
    var meterPeak = 0.0
    var isActive: Bool { target != nil }
    var canSetVolume: Bool { target?.stack != nil && target?.channel != nil }
    var isPlaying = false
    var isSoloed = false
    var isSoloMuted = false
    var isMuted = false
    var isMuteMixed = false
    var isDragging = false
    var minDB = -96.0
    var maxDB = 12.0

    static var emptyBank: [Self] { (0..<10).map { Self(id: $0) } }
}

// Decode before publishing. Codable distinguishes JSON booleans from numbers,
// including true/false where Swift casts from NSNumber otherwise accept 1/0.
private struct MixerSnapshot: Decodable {
    struct Strip: Decodable {
        let index, lane: Int
        let role: String
        let roleUIDs: [String]
        let name, roleColor, clipHandle, audioEffectStackHandle, effectStackHandle, volumeChannelHandle: String?
        let volumeLinear, volumeDB, minDB, maxDB, meterPeak: Double?
        let playing, soloed, soloMuted, muted, muteMixed, volumeAvailable: Bool
        let targetAmbiguous: Bool?
    }

    let sessionID, sequenceHandle: String
    let frameRate, playheadSeconds: Double
    let isPlaying: Bool
    let count: Int
    let faders: [Strip]

    func bank(connection: UUID) throws -> [FaderState] {
        var bank = FaderState.emptyBank
        let invalid = SpliceKitBridge.BridgeError.invalidResponse
        guard !sessionID.isEmpty, !sequenceHandle.isEmpty, count == faders.count, count <= bank.count,
              playheadSeconds.isFinite, playheadSeconds < Double(Int.max),
              frameRate >= 0, frameRate < Double(Int.max) else { throw invalid }

        var roles = Set<String>()
        for strip in faders {
            let i = strip.index
            guard bank.indices.contains(i), i < count, bank[i].role == nil,
                  !strip.role.isEmpty, roles.insert(strip.role).inserted,
                  !strip.roleUIDs.contains("") else { throw invalid }
            var fader = FaderState(id: i)
            fader.role = strip.role
            fader.roleColorHex = strip.roleColor
            fader.clipName = strip.name ?? ""
            fader.lane = strip.lane
            fader.targetAmbiguous = strip.targetAmbiguous ?? false
            fader.meterPeak = strip.meterPeak ?? 0
            fader.isPlaying = strip.playing
            fader.isSoloed = strip.soloed
            fader.isSoloMuted = strip.soloMuted
            fader.isMuted = strip.muted
            fader.isMuteMixed = strip.muteMixed
            fader.minDB = strip.minDB ?? -96
            fader.maxDB = strip.maxDB ?? 12
            guard fader.minDB < fader.maxDB, (fader.maxDB - fader.minDB).isFinite,
                  fader.meterPeak.isFinite, fader.meterPeak >= 0 else { throw invalid }

            let stack = strip.audioEffectStackHandle ?? strip.effectStackHandle
            if fader.targetAmbiguous {
                guard !strip.playing, !strip.volumeAvailable, strip.volumeChannelHandle == nil,
                      strip.clipHandle == nil, stack == nil else { throw invalid }
            }
            if strip.volumeAvailable {
                guard let channel = strip.volumeChannelHandle, !channel.isEmpty,
                      let stack, !stack.isEmpty, let clip = strip.clipHandle, !clip.isEmpty,
                      let db = strip.volumeDB, db.isFinite,
                      let linear = strip.volumeLinear, linear.isFinite, linear >= 0 else { throw invalid }
                fader.volumeLinear = linear
                fader.volumeDB = db
            } else if strip.volumeChannelHandle != nil {
                throw invalid
            }
            // A managed role may have no current clip or volume channel.
            if let clip = strip.clipHandle, !clip.isEmpty {
                fader.target = MixerTarget(connection: connection, sessionID: sessionID, sequenceHandle: sequenceHandle,
                                           role: strip.role, clipHandle: clip, roleUIDs: strip.roleUIDs, index: i, lane: strip.lane,
                                           stack: stack, channel: strip.volumeChannelHandle)
            }
            bank[i] = fader
        }
        return bank
    }
}

@MainActor
final class MixerModel: ObservableObject {
    @Published private(set) var faders = FaderState.emptyBank
    @Published private(set) var isConnected = false
    @Published private(set) var lastError: String?
    @Published private(set) var playheadSeconds = 0.0
    @Published private(set) var frameRate = 0.0
    @Published private(set) var isTransportPlaying = false

    private let bridge: SpliceKitBridge
    private var pollTimer: Timer?
    private var pollID: UUID?
    private var editError: String?

    convenience init() { self.init(bridge: SpliceKitBridge()) }

    init(bridge: SpliceKitBridge) {
        self.bridge = bridge
        bridge.onDisconnect = { [weak self] in self?.invalidate() }
    }

    func start() {
        bridge.connect()
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.pollTimer != nil else { return }
                await self.poll()
            }
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        bridge.disconnect()
    }

    private func invalidate(_ error: Error? = nil) {
        let wasEditing = drag != nil
        drag = nil
        pollID = nil
        faders = FaderState.emptyBank
        isConnected = false
        playheadSeconds = 0
        frameRate = 0
        isTransportPlaying = false
        if wasEditing {
            editError = error?.localizedDescription ?? "Volume action unconfirmed. Check the curve before adjusting it again."
        }
        lastError = editError ?? error?.localizedDescription
        // A missing or malformed acknowledgement has an unknown edit outcome.
        // Closing this connection releases any pending host action without replay.
        if wasEditing && bridge.isConnected { bridge.disconnect() }
    }

    func poll() async {
        guard pollID == nil else { return }
        guard bridge.isConnected, let connection = bridge.session else {
            bridge.connect()
            return
        }
        let request = UUID()
        pollID = request
        defer { if pollID == request { pollID = nil } }
        do {
            let result = try await bridge.call("mixer.getState", params: ["maxFaders": faders.count])
            guard pollID == request, connection == bridge.session else { return }
            guard result["sequenceHandle"] != nil, result["sessionID"] != nil else {
                throw SpliceKitBridge.BridgeError.rpc(nil, "Refresh with a SpliceKit bridge that identifies the mixer session and project.")
            }
            let data = try JSONSerialization.data(withJSONObject: result)
            let snapshot = try JSONDecoder().decode(MixerSnapshot.self, from: data)
            var bank = try snapshot.bank(connection: connection)
            for i in bank.indices where bank[i].target == faders[i].target {
                bank[i].bindingID = faders[i].bindingID
                if faders[i].isDragging {
                    bank[i].isDragging = true
                    bank[i].volumeDB = faders[i].volumeDB
                    bank[i].volumeLinear = faders[i].volumeLinear
                }
            }
            if let drag, bank[drag.strip.id].bindingID != drag.strip.bindingID {
                // getState closes a displaced host action before publishing
                // the replacement strip. Drop all queued events for the old one.
                self.drag = nil
            }
            lastError = editError
            isConnected = true
            playheadSeconds = snapshot.playheadSeconds
            frameRate = snapshot.frameRate
            isTransportPlaying = snapshot.isPlaying
            faders = bank
        } catch {
            if pollID == request && connection == bridge.session { invalidate(error) }
        }
    }

    private func current(_ strip: FaderState) -> Bool {
        isConnected && bridge.isConnected && strip.target?.connection == bridge.session &&
        faders.indices.contains(strip.id) && strip.isActive && faders[strip.id].bindingID == strip.bindingID &&
        faders[strip.id].target == strip.target
    }

    // The view supplies events synchronously. A single drain awaits Begin,
    // coalesces intermediate values and sends End after the last write.
    private final class Drag {
        let id: UUID
        let strip: FaderState
        let params: [String: Any]
        var began = false
        var ending = false
        var sending = false
        var pendingDB: Double?

        init(strip: FaderState, target: MixerTarget, stack: String, channel: String) {
            let identifier = UUID()
            id = identifier
            self.strip = strip
            var fields = target.parameters
            fields["gestureID"] = identifier.uuidString
            fields["effectStackHandle"] = stack
            fields["handle"] = channel
            params = fields
        }
    }

    private var drag: Drag?
    private(set) var editTask: Task<Void, Never>?

    func beginVolumeChange(_ strip: FaderState) -> UUID? {
        guard drag == nil, current(strip), let target = strip.target,
              let stack = target.stack, let channel = target.channel else { return nil }
        let next = Drag(strip: strip, target: target, stack: stack, channel: channel)
        drag = next
        schedule(next)
        return next.id
    }

    func setVolume(_ id: UUID, db: Double) {
        guard let drag, drag.id == id, !drag.ending, current(drag.strip), db.isFinite else { return }
        drag.pendingDB = db
        schedule(drag)
    }

    func endVolumeChange(_ id: UUID) {
        guard let drag, drag.id == id, !drag.ending else { return }
        drag.ending = true
        schedule(drag)
    }

    func resetVolume(_ strip: FaderState) async {
        if drag?.ending == true { await editTask?.value }
        guard let id = beginVolumeChange(strip) else { return }
        setVolume(id, db: 0)
        endVolumeChange(id)
    }

    private func schedule(_ edit: Drag) {
        guard !edit.sending else { return }
        edit.sending = true
        editTask = Task { await drain(edit) }
    }

    private func call(_ method: String, _ edit: Drag, db: Double? = nil) async throws -> [String: Any] {
        var params = edit.params
        if let db { params["volumeDB"] = db }
        let reply = try await bridge.call(method, params: params)
        guard drag === edit, current(edit.strip),
              Self.confirmed(reply), reply["gestureID"] as? String == edit.id.uuidString else {
            throw SpliceKitBridge.BridgeError.invalidResponse
        }
        return reply
    }

    private static func confirmed(_ reply: [String: Any]) -> Bool {
        guard let ok = reply["ok"] as? NSNumber, CFGetTypeID(ok) == CFBooleanGetTypeID() else { return false }
        return ok.boolValue
    }

    private static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }

    private func drain(_ edit: Drag) async {
        defer { edit.sending = false }
        guard drag === edit, current(edit.strip), let target = edit.strip.target else { return }
        do {
            if !edit.began {
                let reply = try await call("mixer.volumeBegin", edit)
                guard reply["effectStackHandle"] as? String == target.stack else {
                    throw SpliceKitBridge.BridgeError.invalidResponse
                }
                edit.began = true
                faders[target.index].isDragging = true
            }
            while let db = edit.pendingDB {
                edit.pendingDB = nil
                let reply = try await call("mixer.setVolume", edit, db: db)
                let expected = db <= -144 ? 0 : min(3.98, pow(10, min(db, 12) / 20))
                guard reply["handle"] as? String == target.channel,
                      let actual = Self.number(reply["volumeDB"]),
                      let gain = Self.number(reply["volumeLinear"]), gain >= 0,
                      abs(gain - expected) <= min(1, expected) * 0.000001 else {
                    throw SpliceKitBridge.BridgeError.invalidResponse
                }
                faders[target.index].volumeDB = actual
                faders[target.index].volumeLinear = gain
            }
            if edit.ending {
                let reply = try await call("mixer.volumeEnd", edit)
                guard reply["effectStackHandle"] as? String == target.stack else {
                    throw SpliceKitBridge.BridgeError.invalidResponse
                }
                drag = nil
                faders[target.index].isDragging = false
                editError = nil
                lastError = nil
            }
        } catch {
            if drag === edit { invalidate(error) }
        }
    }

    func toggleSolo(_ strip: FaderState) async { await toggle("mixer.setSolo", strip) }
    func toggleMute(_ strip: FaderState) async { await toggle("mixer.setMute", strip) }

    private func toggle(_ method: String, _ strip: FaderState) async {
        guard current(strip), let target = strip.target else { return }
        var params = target.parameters
        params["mode"] = "toggle"
        do {
            let result = try await bridge.call(method, params: params)
            guard current(strip) else { return }
            guard Self.confirmed(result), result["role"] as? String == target.role,
                  Self.number(result["index"]) == Double(target.index) else {
                throw SpliceKitBridge.BridgeError.invalidResponse
            }
            editError = nil
            await poll()
        } catch {
            if current(strip) {
                editError = error.localizedDescription
                invalidate(error)
            }
        }
    }
}
