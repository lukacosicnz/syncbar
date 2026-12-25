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
                    throw tunnel.isOpen ? error : Tunnel.connectionLost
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

/// One ssh connection that first tells where Syncthing's API is and then leads there.
///
/// The address is only known after logging in, and a second connection could mean asking for the password
/// again. So this one accepts instructions on a control socket, and the tunnel is added through that.
private final class Tunnel: Sendable {
    static let connectionLost = ServerSetupError.failed(step: .connect, message: "The connection to the server was lost.")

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
        guard let url = URL(string: "\(configuration.usesTLS ? "https" : "http")://127.0.0.1:\(port)") else { throw Self.connectionLost }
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
        guard !hasStarted else { throw Self.connectionLost }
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
            guard isOpen else { throw Self.connectionLost }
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
        guard isOpen else { return Self.connectionLost }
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
