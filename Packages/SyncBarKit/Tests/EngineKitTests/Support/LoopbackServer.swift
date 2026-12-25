import CryptoKit
import Foundation
import Network
import Synchronization
@testable import EngineKit

/// A web server on 127.0.0.1 that plays GitHub, on good days and bad ones.
final class LoopbackServer: Sendable {
    struct Page: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        /// Promise this much, whatever is sent.
        var announcedSize: Int?
        /// Send the body in this many pieces, with a pause after each.
        var pieces = 1
        var pause: TimeInterval = 0
    }
    private struct State {
        var pages: [String: Page] = [:]
        var requests: [String] = []
        var messages: [String] = []
    }

    private let state = Mutex(State())
    private let listener: NWListener
    let address: String

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let listener = listener
        let ready = AsyncStream.makeStream(of: UInt16.self)
        listener.stateUpdateHandler = { if case .ready = $0, let port = listener.port { ready.continuation.yield(port.rawValue) } }
        let connections = AsyncStream.makeStream(of: NWConnection.self)
        listener.newConnectionHandler = { connections.continuation.yield($0) }
        listener.start(queue: .global())
        var ports = ready.stream.makeAsyncIterator()
        address = "http://127.0.0.1:\(await ports.next() ?? 0)"
        Task { [weak self] in
            for await connection in connections.stream {
                guard let self else { return }
                connection.start(queue: .global())
                Task { await self.answer(connection) }
            }
        }
    }
    deinit { listener.cancel() }

    /// Everything that was asked for, as paths.
    var requests: [String] { state.withLock { $0.requests } }
    /// The same, with all headers.
    var messages: [String] { state.withLock { $0.messages } }
    func serve(_ page: Page, at path: String) { state.withLock { $0.pages[path] = page } }

    /// Publishes `archive` as the latest release, described the way GitHub does.
    func publish(_ archive: Data, version: String = "v2.2.0", size: Int? = nil, sha256: String? = nil, page: Page? = nil) {
        let name = "syncthing-macos-universal-\(version).zip"
        let hash = sha256 ?? SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        serve(Page(body: Data(releaseDescription(version: version, assets: [(name, size ?? archive.count, "\"sha256:\(hash)\"", "\(address)/\(name)")]).utf8)), at: "/latest")
        serve(page ?? Page(body: archive), at: "/" + name)
    }

    private func answer(_ connection: NWConnection) async {
        defer { connection.cancel() }
        guard let request = await receive(connection), let path = request.split(separator: " ").dropFirst().first.map(String.init) else { return }
        let page = state.withLock { state in
            state.requests.append(path)
            state.messages.append(request)
            return state.pages[path] ?? Page(status: 404)
        }
        let headers = page.headers.map { "\($0): \($1)\r\n" }.joined()
        await send("HTTP/1.1 \(page.status) X\r\n\(headers)Content-Length: \(page.announcedSize ?? page.body.count)\r\nConnection: close\r\n\r\n".data(using: .utf8), over: connection)
        let size = max(1, (page.body.count + page.pieces - 1) / page.pieces)
        for start in stride(from: 0, to: page.body.count, by: size) {
            guard await send(page.body[start..<min(start + size, page.body.count)], over: connection) else { return }
            if page.pause > 0 { try? await Task.sleep(for: .seconds(page.pause)) }
        }
    }

    private func receive(_ connection: NWConnection) async -> String? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                continuation.resume(returning: data.map { String(decoding: $0, as: UTF8.self) })
            }
        }
    }

    @discardableResult
    private func send(_ data: Data?, over connection: NWConnection) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { continuation.resume(returning: $0 == nil) })
        }
    }
}

func releaseDescription(version: String = "v2.2.0", assets: [(name: String, size: Int, digest: String, url: String)]) -> String {
    let list = assets.map { #"{"name":"\#($0.name)","size":\#($0.size),"digest":\#($0.digest),"state":"uploaded","browser_download_url":"\#($0.url)"}"# }
    return #"{"tag_name":"\#(version)","draft":false,"prerelease":false,"assets":[\#(list.joined(separator: ","))]}"#
}
