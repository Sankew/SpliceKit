import Combine
import CoreFoundation
import Foundation
import Network

// Keep transport callbacks and the mixer UI on the same actor. A test
// connection can deliver a delayed event without opening a listener.
@MainActor
protocol MixerConnection: AnyObject {
    func start(_ update: @escaping @MainActor @Sendable (NWConnection.State) -> Void)
    func receive(_ completion: @escaping @MainActor @Sendable (Data?, Bool) -> Void)
    func send(_ data: Data, completion: @escaping @MainActor @Sendable (NWError?) -> Void)
    func cancel()
}

@MainActor
private final class MixerTCPConnection: MixerConnection {
    private let socket = NWConnection(host: "127.0.0.1", port: 9876, using: .tcp)

    func start(_ update: @escaping @MainActor @Sendable (NWConnection.State) -> Void) {
        socket.stateUpdateHandler = { state in
            DispatchQueue.main.async { update(state) }
        }
        socket.start(queue: DispatchQueue(label: "com.splicekit.mixer.connection"))
    }

    func receive(_ completion: @escaping @MainActor @Sendable (Data?, Bool) -> Void) {
        socket.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
            DispatchQueue.main.async { completion(data, complete || error != nil) }
        }
    }

    func send(_ data: Data, completion: @escaping @MainActor @Sendable (NWError?) -> Void) {
        socket.send(content: data, completion: .contentProcessed { error in
            DispatchQueue.main.async { completion(error) }
        })
    }

    func cancel() { socket.cancel() }
}

/// Newline-delimited JSON-RPC client for the standalone mixer.
@MainActor
final class SpliceKitBridge: ObservableObject {
    @Published private(set) var isConnected = false

    typealias Timeout = @MainActor () -> Void
    typealias Schedule = @MainActor (Int, @escaping Timeout) -> Timeout

    private struct PendingCall {
        let continuation: CheckedContinuation<[String: Any], Error>
        let cancelTimeout: Timeout
    }

    private let makeConnection: @MainActor () -> any MixerConnection
    private let schedule: Schedule
    private var connection: (any MixerConnection)?
    private(set) var session: UUID?
    var onDisconnect: (@MainActor () -> Void)?
    private var cancelConnectTimeout: Timeout?
    private var requestID = 0
    private var pending: [Int: PendingCall] = [:]
    private var receiveBuffer = Data()

    convenience init() {
        self.init(makeConnection: { MixerTCPConnection() }, schedule: { seconds, callback in
            let timer = Task { @MainActor in
                do {
                    try await Task.sleep(for: .seconds(seconds))
                } catch {
                    return
                }
                callback()
            }
            return { timer.cancel() }
        })
    }

    init(makeConnection: @escaping @MainActor () -> any MixerConnection, schedule: @escaping Schedule) {
        self.makeConnection = makeConnection
        self.schedule = schedule
    }

    func connect() {
        // The model polls every 100 ms, including while a connection opens.
        guard connection == nil else { return }
        let transport = makeConnection()
        let token = UUID()
        connection = transport
        session = token
        cancelConnectTimeout = schedule(5) { [weak self] in
            guard let self, self.session == token, !self.isConnected else { return }
            self.disconnect()
        }
        transport.start { [weak self] state in
            guard let self, self.session == token else { return }
            switch state {
            case .ready:
                guard !self.isConnected else { return }
                self.cancelConnectTimeout?()
                self.cancelConnectTimeout = nil
                self.isConnected = true
                self.receiveNext(token)
            case .failed, .cancelled:
                self.disconnect()
            case .waiting:
                // A new connection may still become ready before its deadline.
                if self.isConnected { self.disconnect() }
            default:
                break
            }
        }
    }

    func disconnect() {
        // Invalidate the old callbacks before cancel() can trigger any of them.
        let old = connection
        session = nil
        connection = nil
        cancelConnectTimeout?()
        cancelConnectTimeout = nil
        receiveBuffer.removeAll()
        for id in Array(pending.keys) {
            finish(id, .failure(BridgeError.disconnected))
        }
        isConnected = false
        onDisconnect?()
        old?.cancel()
    }

    func call(_ method: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        try Task.checkCancellation()
        guard let connection, let session, isConnected else { throw BridgeError.notConnected }
        requestID += 1
        let id = requestID
        var request: [String: Any] = ["method": method, "id": id]
        if !params.isEmpty { request["params"] = params }
        var line = try JSONSerialization.data(withJSONObject: request)
        line.append(0x0A)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard self.session == session else {
                    continuation.resume(throwing: BridgeError.disconnected)
                    return
                }
                // The native editor dispatch can take 20 s. A later timeout
                // leaves the edit outcome unknown, so never replay it.
                let cancel = schedule(25) { [weak self] in
                    guard let self, self.session == session, self.pending[id] != nil else { return }
                    self.finish(id, .failure(BridgeError.timedOut))
                    self.disconnect()
                }
                pending[id] = PendingCall(continuation: continuation, cancelTimeout: cancel)
                connection.send(line) { [weak self] error in
                    guard let error, let self, self.session == session, self.pending[id] != nil else { return }
                    self.finish(id, .failure(error))
                    self.disconnect()
                }
            }
        } onCancel: {
            Task { @MainActor in self.finish(id, .failure(CancellationError())) }
        }
    }

    // Remove first. Late sends, replies, disconnects and deadlines cannot
    // resume the same continuation twice. IDs are never reused on reconnect.
    private func finish(_ id: Int, _ result: Result<[String: Any], Error>) {
        guard let call = pending.removeValue(forKey: id) else { return }
        call.cancelTimeout()
        call.continuation.resume(with: result)
    }

    private func receiveNext(_ token: UUID) {
        guard session == token else { return }
        connection?.receive { [weak self] data, ended in
            guard let self, self.session == token else { return }
            if let data {
                self.receiveBuffer.append(data)
                self.processBuffer()
            }
            if ended {
                self.disconnect()
            } else {
                self.receiveNext(token)
            }
        }
    }

    private func processBuffer() {
        while let newline = receiveBuffer.firstIndex(of: 0x0A) {
            let line = receiveBuffer[..<newline]
            receiveBuffer.removeSubrange(...newline)
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let number = json["id"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let id = number as? Int, pending[id] != nil else {
                continue // notifications, malformed frames and stale replies
            }
            if let error = Self.replyError(json) {
                finish(id, .failure(error))
            } else if let result = json["result"] as? [String: Any] {
                if let error = Self.replyError(result) {
                    finish(id, .failure(error))
                } else {
                    finish(id, .success(result))
                }
            } else if json["result"] == nil && (json["faders"] != nil || json["ok"] != nil) {
                // Older bridges return mixer data at the top level.
                finish(id, .success(json))
            } else {
                finish(id, .failure(BridgeError.invalidResponse))
            }
        }
    }

    private static func replyError(_ reply: [String: Any]) -> BridgeError? {
        guard let value = reply["error"], !(value is NSNull) else {
            return reply["ok"] as? Bool == false ? .rpc(nil, "Mixer request failed") : nil
        }
        if let message = value as? String { return .rpc(nil, message) }
        guard let error = value as? [String: Any] else { return .invalidResponse }
        return .rpc(error["code"] as? Int, error["message"] as? String ?? "Mixer request failed")
    }

    enum BridgeError: LocalizedError {
        case notConnected
        case disconnected
        case timedOut
        case invalidResponse
        case rpc(Int?, String)

        var errorDescription: String? {
            switch self {
            case .notConnected: return "Not connected to SpliceKit bridge"
            case .disconnected: return "Disconnected from SpliceKit bridge"
            case .timedOut: return "Mixer request timed out. The edit may still complete."
            case .invalidResponse: return "Invalid response from SpliceKit bridge"
            case .rpc(_, let message): return message
            }
        }
    }
}
