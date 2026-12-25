import Foundation
import Network

/// Answers like Syncthing's REST API, as far as `RemoteDaemon` and its tests need that. The key is the one
/// from the configuration that `FakeServer` creates. Whoever wants to change something is sent elsewhere.
final class FakeAPI: Sendable {
    private let listener: NWListener

    /// Returns when it can be reached.
    init(port: Int) async throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(integerLiteral: UInt16(port)))
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                connection.send(content: Self.answer(to: request), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        let states = AsyncStream<NWListener.State> { continuation in listener.stateUpdateHandler = { continuation.yield($0) } }
        listener.start(queue: .global())
        for await state in states {
            switch state {
            case .ready: return
            case .failed(let error): throw error
            default: continue
            }
        }
    }

    deinit { listener.cancel() }

    private static func answer(to request: String) -> Data {
        if request.hasPrefix("POST ") { return Data("HTTP/1.1 307 Temporary Redirect\r\nX-Syncthing-Id: \(FakeServer.id)\r\nLocation: /rest/system/version\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8) }
        let isAllowed = request.localizedCaseInsensitiveContains("X-API-Key: secret-key\r\n")
        let body = isAllowed ? #"{"version": "v9.1.0", "longVersion": "syncthing v9.1.0", "os": "linux", "arch": "amd64", "ping": "pong"}"# : "Forbidden"
        return Data("""
            HTTP/1.1 \(isAllowed ? "200 OK" : "403 Forbidden")\r
            X-Syncthing-Id: \(FakeServer.id)\r
            X-Syncthing-Version: v9.1.0\r
            Content-Length: \(body.utf8.count)\r
            Connection: close\r
            \r
            \(body)
            """.utf8)
    }
}

extension FakeServer {
    /// Plays the far end of the tunnel, once `RemoteDaemon` asks for one.
    func answerTunnel() async throws -> FakeAPI? {
        guard try await eventually({ state("forward")?.hasSuffix("\n") == true }),
              let port = state("forward")?.split(separator: ":").dropFirst().first.flatMap({ Int($0) }) else { return nil }
        let api = try await FakeAPI(port: port)
        try set("forwarded")
        return api
    }
}
