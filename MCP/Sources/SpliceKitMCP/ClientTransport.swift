import Darwin
import Foundation
import Logging
import MCP

/// Standard input and output for one client.
///
/// The SDK's stdio transport looks for input every 10 ms, which delays each request
/// and wakes an idle server 100 times a second. This one sleeps in poll(2) until the
/// client writes. It also writes each message whole, so a reply that fills the pipe
/// can't be split by another.
///
/// Experimental client capabilities may be objects, as the MCP specification allows.
/// The SDK reads only strings there and would refuse to start. SpliceKit doesn't use any of them.
actor ClientTransport: Transport {
    nonisolated let logger = Logger(label: "splicekit.mcp") { _ in SwiftLogNoOpLogHandler() }
    private let input: Int32
    private let output: Int32
    private let writes = DispatchQueue(label: "splicekit.mcp.output")
    private let messages: AsyncThrowingStream<Data, Swift.Error>
    private let incoming: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private var reading = false

    init(input: Int32 = STDIN_FILENO, output: Int32 = STDOUT_FILENO) {
        self.input = input
        self.output = output
        (messages, incoming) = AsyncThrowingStream.makeStream()
    }

    func connect() async throws {
        guard !reading else { return }
        reading = true
        let input = input, incoming = incoming
        // A blocked read must not hold one of Swift's shared concurrency threads.
        Thread.detachNewThread { Self.readLines(from: input, into: incoming) }
    }

    func disconnect() async { incoming.finish() }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> { messages }

    func send(_ data: Data) async throws {
        let output = output
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Swift.Error>) in
            writes.async { done.resume(with: Result { try Self.write(data + [10], to: output) }) }
        }
    }

    private static func readLines(from input: Int32, into incoming: AsyncThrowingStream<Data, Swift.Error>.Continuation) {
        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(input, &chunk, chunk.count)
            if count < 0, retry(input, POLLIN) { continue }
            guard count > 0 else { break }
            var searchStart = pending.endIndex
            pending.append(contentsOf: chunk.prefix(count))
            while let newline = pending[searchStart...].firstIndex(of: 10) {
                if newline > pending.startIndex { incoming.yield(readable(Data(pending[..<newline]))) }
                pending.removeSubrange(...newline)
                searchStart = pending.startIndex
            }
        }
        incoming.finish()
    }

    private static func write(_ data: Data, to output: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.write(output, bytes.baseAddress!.advanced(by: sent), bytes.count - sent)
                if count < 0, retry(output, POLLOUT) { continue }
                guard count > 0 else { throw MCPError.transportError(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)) }
                sent += count
            }
        }
    }

    /// Whether to repeat a call that failed. The client may have left its pipe
    /// non-blocking, so wait here until the descriptor is ready.
    private static func retry(_ descriptor: Int32, _ event: Int32) -> Bool {
        if errno == EINTR { return true }
        guard errno == EAGAIN else { return false }
        var ready = pollfd(fd: descriptor, events: Int16(event), revents: 0)
        return Darwin.poll(&ready, 1, -1) > 0 || errno == EINTR
    }

    static func readable(_ message: Data) -> Data {
        guard message.range(of: Data("\"experimental\"".utf8)) != nil,
              var request = try? JSONSerialization.jsonObject(with: message) as? [String: Any],
              request["method"] as? String == "initialize",
              var params = request["params"] as? [String: Any],
              var capabilities = params["capabilities"] as? [String: Any],
              capabilities.removeValue(forKey: "experimental") != nil else { return message }
        params["capabilities"] = capabilities
        request["params"] = params
        return (try? JSONSerialization.data(withJSONObject: request)) ?? message
    }
}
