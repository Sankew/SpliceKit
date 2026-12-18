// No listening port, running editor or wall-clock delay. State, network
// callbacks and deadlines are all delivered explicitly on the mixer actor.
import Darwin
import Foundation
import Network

@MainActor
private final class Transport: MixerConnection {
    struct Sent {
        let id: Int
        let complete: @MainActor @Sendable (NWError?) -> Void
    }

    var state: (@MainActor @Sendable (NWConnection.State) -> Void)?
    var reader: (@MainActor @Sendable (Data?, Bool) -> Void)?
    var cancellations = 0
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
        let item = Sent(id: request["id"] as! Int, complete: completion)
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
    }
}
