import Foundation
import Logging
import MCP

/// Standard input and output, accepting clients whose experimental capabilities are
/// objects, as the MCP specification allows. The SDK reads only strings there and
/// would refuse to start. SpliceKit doesn't use any of them.
actor ClientTransport: Transport {
    private let base = StdioTransport()
    nonisolated let logger = Logger(label: "splicekit.mcp") { _ in SwiftLogNoOpLogHandler() }

    func connect() async throws { try await base.connect() }
    func disconnect() async { await base.disconnect() }
    func send(_ data: Data) async throws { try await base.send(data) }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        let base = base
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await message in await base.receive() { continuation.yield(Self.readable(message)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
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
