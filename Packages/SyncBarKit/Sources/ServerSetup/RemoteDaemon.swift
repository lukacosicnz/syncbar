import Foundation
import Synchronization
import SyncthingKit

/// Talks to the Syncthing on a server as if it ran on this Mac.
///
/// Its API can only be reached from the server itself, and that's how it should stay. This opens a
/// tunnel through ssh for as long as it's needed and closes it again. Nothing is changed on the server.
public struct RemoteDaemon: Sendable {
    private let askPassHelper: URL?
    /// Tests put a stand-in here.
    var ssh = SSHClient()

    /// - Parameter askPassHelper: See `ServerSetup.init`.
    public init(askPassHelper: URL?) { self.askPassHelper = askPassHelper }

    /// Logs in once, looks up the address and the API key of the server's Syncthing, and runs `body` with a
    /// client that leads there. By the time this returns or throws, the tunnel is closed.
    ///
    /// Problems on the way are thrown as `ServerSetupError`. Errors from `body` arrive unchanged, unless the
    /// connection broke. The key is never part of an error, and it doesn't leave this process.
    /// - Parameter mayAsk: Whether this may bother the user with a question, such as for a password. If not and
    ///   ssh would have to ask, this fails right away. (A key agent like 1Password can still ask by itself.)
    public func withClient<T: Sendable>(for target: SSHTarget, mayAsk: Bool,
                                        _ body: @escaping @Sendable (SyncthingClient) async throws -> T) async throws -> T {
        var ssh = ssh
        ssh.askPassHelper = mayAsk ? askPassHelper : nil
        ssh.connectTimeout = mayAsk ? 15 : 8
        let tunnel = try Tunnel(to: try target.resolved(), with: ssh)

        let result: Result<T, any Error>
        do {
            result = .success(try await withTaskCancellationHandler {
                let client = try await tunnel.open()
                do {
                    return try await body(client)
                } catch {
                    throw tunnel.isOpen ? error : ServerSetupError.connectionLost
                }
            } onCancel: {
                tunnel.terminate()
            })
        } catch {
            result = .failure(Task.isCancelled ? ServerSetupError.cancelled : error)
        }
        await tunnel.close()
        return try result.get()
    }
}

extension ServerSetupError {
    static let connectionLost = ServerSetupError.failed(step: .connect, message: "The connection to the server was lost.")

    /// For errors from `RemoteDaemon` and `RemoteDaemonPool`: the server or its Syncthing didn't answer, or the
    /// connection was closed. Unlike a refused login, that can be over by itself when the server is back.
    public var isConnectionLoss: Bool {
        switch self {
        case .hostNotFound, .unreachable, .cancelled, .failed(step: .start, _): true
        default: self == .connectionLost
        }
    }
}

/// Reuses an open non-interactive Syncthing tunnel across frequent background checks, closing it after
/// an idle period or immediately on failure or shutdown. Never used when SSH may ask the user a question.
public actor RemoteDaemonPool {
    private struct Entry {
        let id = UUID()
        let tunnel: Tunnel
        let client: SyncthingClient
        var lastUsed: ContinuousClock.Instant
        var active: Int
        var idleTask: Task<Void, Never>?
    }

    private let ssh: SSHClient
    private let idleTimeout: Duration
    private var entries: [SSHTarget: Entry] = [:]
    private var opening: [SSHTarget: Task<Entry, any Error>] = [:]
    private var generation = 0

    public init(idleTimeout: Duration = .seconds(60)) {
        var ssh = SSHClient()
        ssh.askPassHelper = nil
        ssh.connectTimeout = 8
        self.ssh = ssh
        self.idleTimeout = idleTimeout
    }

    init(ssh: SSHClient, idleTimeout: Duration = .seconds(60)) {
        var client = ssh
        client.askPassHelper = nil
        self.ssh = client
        self.idleTimeout = idleTimeout
    }

    public func withClient<T: Sendable>(for target: SSHTarget,
                                        _ body: @escaping @Sendable (SyncthingClient) async throws -> T) async throws -> T {
        let resolved = try target.resolved()
        let (entry, reused) = try await acquire(resolved)
        do {
            let value = try await body(entry.client)
            release(for: resolved, id: entry.id, failed: !entry.tunnel.isOpen)
            return value
        } catch {
            let dead = !entry.tunnel.isOpen || Self.isConnectionFailure(error)
            release(for: resolved, id: entry.id, failed: dead)
            if reused && dead && !Task.isCancelled {
                // The cached tunnel dropped or Syncthing restarted; retry once on a fresh tunnel.
                let (fresh, _) = try await acquire(resolved)
                do {
                    let value = try await body(fresh.client)
                    release(for: resolved, id: fresh.id, failed: !fresh.tunnel.isOpen)
                    return value
                } catch {
                    let freshDead = !fresh.tunnel.isOpen || Self.isConnectionFailure(error)
                    release(for: resolved, id: fresh.id, failed: freshDead)
                    throw fresh.tunnel.isOpen ? error : ServerSetupError.connectionLost
                }
            }
            throw entry.tunnel.isOpen ? error : ServerSetupError.connectionLost
        }
    }

    public func closeAll() async {
        generation += 1
        for task in opening.values { task.cancel() }
        opening.removeAll()
        let current = Array(entries.values)
        entries.removeAll()
        for entry in current {
            entry.idleTask?.cancel()
            await entry.tunnel.close()
        }
    }

    private static func isConnectionFailure(_ error: any Error) -> Bool {
        if let syncthing = error as? SyncthingError {
            switch syncthing {
            case .notRunning, .timedOut, .unauthorized, .transport, .notSyncthing: return true
            default: return false
            }
        }
        return false
    }

    private func acquire(_ target: SSHTarget) async throws -> (Entry, Bool) {
        if var existing = entries[target] {
            if existing.tunnel.isOpen {
                existing.idleTask?.cancel()
                existing.idleTask = nil
                existing.active += 1
                let staleProbe = ContinuousClock.now - existing.lastUsed >= .seconds(5)
                entries[target] = existing
                if staleProbe {
                    if (try? await existing.client.identify(timeout: 5)) == nil || !existing.tunnel.isOpen {
                        release(for: target, id: existing.id, failed: true)
                    } else {
                        return (existing, true)
                    }
                } else {
                    return (existing, true)
                }
            } else {
                entries[target] = nil
                existing.idleTask?.cancel()
                let tunnel = existing.tunnel
                Task { await tunnel.close() }
            }
        }

        let gen = generation
        let task: Task<Entry, any Error>
        if let inflight = opening[target] {
            task = inflight
        } else {
            let ssh = self.ssh
            task = Task {
                let tunnel = try Tunnel(to: target, with: ssh)
                do {
                    let client = try await withTaskCancellationHandler {
                        try await tunnel.open()
                    } onCancel: {
                        tunnel.terminate()
                    }
                    return Entry(tunnel: tunnel, client: client, lastUsed: .now, active: 0)
                } catch {
                    await tunnel.close()
                    throw Task.isCancelled ? ServerSetupError.cancelled : error
                }
            }
            opening[target] = task
        }

        do {
            var entry = try await task.value
            if opening[target] == task { opening[target] = nil }
            guard gen == generation else {
                await entry.tunnel.close()
                throw ServerSetupError.connectionLost
            }
            if var installed = entries[target], installed.tunnel.isOpen {
                if installed.id != entry.id {
                    let duplicate = entry.tunnel
                    Task { await duplicate.close() }
                }
                installed.idleTask?.cancel()
                installed.idleTask = nil
                installed.active += 1
                entries[target] = installed
                return (installed, false)
            }
            entry.active = 1
            entry.lastUsed = .now
            entries[target] = entry
            return (entry, false)
        } catch {
            if opening[target] == task { opening[target] = nil }
            throw error
        }
    }

    private func release(for target: SSHTarget, id: UUID, failed: Bool) {
        guard var entry = entries[target], entry.id == id else { return }
        entry.active = max(0, entry.active - 1)
        entry.lastUsed = .now
        if failed || !entry.tunnel.isOpen {
            entries[target] = nil
            entry.idleTask?.cancel()
            let tunnel = entry.tunnel
            Task { await tunnel.close() }
            return
        }
        if entry.active == 0 {
            let delay = idleTimeout
            entry.idleTask = Task {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                await self.evictIfIdle(target: target, id: id)
            }
        }
        entries[target] = entry
    }

    private func evictIfIdle(target: SSHTarget, id: UUID) async {
        guard let entry = entries[target], entry.id == id, entry.active == 0 else { return }
        entries[target] = nil
        await entry.tunnel.close()
    }
}

/// One ssh connection that first tells where Syncthing's API is and then leads there.
///
/// The address is only known after logging in, and a second connection could mean asking for the password
/// again. So this one accepts instructions on a control socket, and the tunnel is added through that.
private final class Tunnel: Sendable {
    private let ssh: SSHClient
    private let target: SSHTarget
    private let folder: URL
    private let process: ChildProcess
    private let messages = Mutex<[String]>([])
    private var socket: String { folder.appending(path: "ssh").path(percentEncoded: false) }

    init(to target: SSHTarget, with ssh: SSHClient) throws(ServerSetupError) {
        // Whoever can open the socket can use the connection, so it goes into a folder of its own that's
        // closed to others. The user's temporary folder would be too long for the name of a socket.
        var template = Array("/tmp/syncbar.XXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw .failed(step: .connect, message: "No temporary folder could be created on this Mac.") }
        folder = URL(filePath: String(decoding: template.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self), directoryHint: .isDirectory)

        var ssh = ssh
        ssh.extraArguments += ["-M", "-S", folder.appending(path: "ssh").path(percentEncoded: false)]
        self.ssh = ssh
        self.target = target
        do {
            process = try ssh.connect(to: target)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    var isOpen: Bool { process.isRunning }

    func open() async throws(ServerSetupError) -> SyncthingClient {
        let configuration = try await readConfiguration()
        // From here on, the output only matters if something goes wrong.
        Task { for await output in process.output { note(output) } }

        let port = try await forward(to: Self.destination(of: configuration))
        guard let url = URL(string: "\(configuration.usesTLS ? "https" : "http")://127.0.0.1:\(port)") else { throw .connectionLost }
        let client = SyncthingClient(endpoint: SyncthingEndpoint(url: url, apiKey: configuration.apiKey))
        do {
            _ = try await client.identify(timeout: 10)
        } catch {
            throw await explain(error)
        }
        return client
    }

    func terminate() { process.terminate() }

    func close() async {
        process.terminate()
        await process.ended()
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Steps

    /// Nothing of what's read here may end up in a log: the configuration contains the API key.
    private func readConfiguration() async throws(ServerSetupError) -> SyncthingConfigFile {
        let mark = RemoteMessage.randomMark()
        let sender = Task { await process.send(Data(RemoteScript(action: .showConfiguration, mark: mark).text.utf8)) }
        defer { sender.cancel() }

        var hasStarted = false
        var xml: [String]?
        var lastLine: String?
        for await output in process.output {
            note(output)
            guard case .line(let line) = output else { continue }
            switch RemoteMessage.parse(line, mark: mark).message {
            case .fact: xml = []
            case .failed(_, let message): throw .failed(step: .connect, message: message)
            case .end:
                do {
                    return try SyncthingConfigFile(xml: Data((xml ?? []).joined(separator: "\n").utf8))
                } catch {
                    throw .failed(step: .configure, message: "The settings of Syncthing on the server can’t be read.")
                }
            case .some: hasStarted = true
            case nil:
                if xml == nil { lastLine = RemoteMessage.printable(line) } else { xml?.append(line) }
            }
        }
        if Task.isCancelled { throw .cancelled }
        guard !hasStarted else { throw .connectionLost }
        await process.ended()
        // The user turned down one of ssh's questions.
        if process.wasTerminated { throw .cancelled }
        throw SSHFailure.error(status: process.exitStatus, messages: messages.withLock(\.self), answer: lastLine, target: target)
    }

    /// Where the tunnel ends, as ssh wants it: `host:port` or the path of a socket.
    private static func destination(of configuration: SyncthingConfigFile) throws(ServerSetupError) -> String {
        guard configuration.guiEnabled else {
            throw .failed(step: .configure, message: "The web interface of Syncthing is switched off on the server, and SyncBar needs it to change settings there.")
        }
        if configuration.guiAddress.hasPrefix("/") { return configuration.guiAddress }
        guard let endpoint = configuration.endpoint, let host = endpoint.url.host(percentEncoded: false) else {
            throw .failed(step: .configure, message: "Syncthing on the server uses “\(configuration.guiAddress)” for its web interface, and SyncBar can’t connect to that.")
        }
        let name = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return "\(name.contains(":") ? "[\(name)]" : name):\(endpoint.port)"
    }

    /// Adds the tunnel to the connection and returns its port on this Mac. ssh only answers once the port is
    /// open, or if it can't be, so there's nothing to wait for.
    private func forward(to destination: String) async throws(ServerSetupError) -> Int {
        for _ in 0..<3 {
            guard let port = Self.freePort() else { break }
            let result = await ChildProcess.result(of: ssh.executable, [
                "-F", "none", "-S", socket, "-O", "forward", "-L", "127.0.0.1:\(port):\(destination)", "--", "tunnel",
            ], timeout: .seconds(5))
            if result?.status == 0 { return port }
            // Another program can have taken the port in the meantime. Anything else won't get better.
            if Task.isCancelled { throw .cancelled }
            guard isOpen else { throw .connectionLost }
        }
        throw .failed(step: .connect, message: "ssh couldn’t open a tunnel to the server.")
    }

    private static func freePort() -> Int? {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        return withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                guard bind(descriptor, generic, length) == 0, getsockname(descriptor, generic, &length) == 0 else { return nil }
                return Int(UInt16(bigEndian: pointer.pointee.sin_port))
            }
        }
    }

    /// The tunnel is there, but nobody answers at its end.
    private func explain(_ error: SyncthingError) async -> ServerSetupError {
        // ssh knows why, but what it says takes another way than the closed connection and can arrive a moment later.
        try? await Task.sleep(for: .milliseconds(300))
        if Task.isCancelled { return .cancelled }
        guard isOpen else { return .connectionLost }
        if messages.withLock({ $0.contains { $0.contains("administratively prohibited") } }) {
            return .failed(step: .connect, message: "The server doesn’t allow tunnels. They can be switched on with “AllowTcpForwarding yes” in /etc/ssh/sshd_config.")
        }
        return .failed(step: .start, message: error == .notRunning ? "Syncthing isn’t running on the server." : error.localizedDescription)
    }

    private func note(_ output: ChildProcess.Output) {
        guard case .diagnostic(let line) = output else { return }
        messages.withLock { $0.append(line) }
    }
}
