import Foundation
import SyncthingKit
import Testing
@testable import ServerSetup

@Suite(.serialized) struct RemoteDaemonTests {
    private static let configuration = """
        <configuration version="50">
          <gui enabled="true" tls="false"><address>127.0.0.1:8384</address><apikey>secret-key</apikey></gui>
        </configuration>
        """

    /// Connects while the far end of the tunnel is being played.
    private func withClient<T: Sendable>(of server: FakeServer, mayAsk: Bool = false, _ body: @escaping @Sendable (SyncthingClient) async throws -> T) async throws -> T {
        var daemon = RemoteDaemon(askPassHelper: URL(filePath: "/helper"))
        daemon.ssh = server.ssh
        async let api = server.answerTunnel()
        let result = try await daemon.withClient(for: server.target, mayAsk: mayAsk, body)
        #expect(try await api != nil)
        return result
    }

    /// Neither the process nor the control socket may be left behind.
    private func isClosed(_ server: FakeServer) throws -> Bool {
        let process = try #require(server.state("pid").flatMap { pid_t($0.trimmingCharacters(in: .newlines)) })
        let arguments = try #require(server.state("arguments")).split(separator: "\n").map(String.init)
        let socket = arguments[try #require(arguments.firstIndex(of: "-S")) + 1]
        return kill(process, 0) != 0 && !FileManager.default.fileExists(atPath: URL(filePath: socket).deletingLastPathComponent().path(percentEncoded: false))
    }

    /// Any of the places that Syncthing 1 and 2 use.
    @Test(arguments: [".local/state/syncthing", ".config/syncthing"])
    func leadsToTheSyncthingOnTheServer(_ folder: String) async throws {
        let server = try FakeServer()
        try server.set("greeting", "Welcome!\n<configuration>\n")
        try server.add(folder + "/config.xml", Self.configuration)
        let version = try await withClient(of: server) { client in
            #expect(client.endpoint.url.host() == "127.0.0.1")
            #expect(client.endpoint.port != 8384)
            return try await client.version().version
        }
        #expect(version == "v9.1.0")
        #expect(server.state("forward")?.hasSuffix(":127.0.0.1:8384\n") == true)
        #expect(try isClosed(server))
    }

    @Test func onlyAsksIfItMay() async throws {
        let server = try FakeServer()
        try server.add(".local/state/syncthing/config.xml", Self.configuration)
        try await withClient(of: server, mayAsk: false) { _ in }
        #expect(server.state("environment")?.contains("ASKPASS") == false)
        #expect(server.state("arguments")?.contains("BatchMode=yes") == true)

        for state in ["forward", "forwarded"] { try server.unset(state) }
        try await withClient(of: server, mayAsk: true) { _ in }
        #expect(server.state("environment")?.contains("SSH_ASKPASS=/helper\n") == true)
        #expect(server.state("arguments")?.contains("BatchMode=no") == true)
    }

    @Test(arguments: [
        ("0.0.0.0:8384", "127.0.0.1:8384"), (":8384", "127.0.0.1:8384"), ("[::1]:9000", "[::1]:9000"), ("192.168.1.5:80", "192.168.1.5:80"), ("/run/syncthing.sock", "/run/syncthing.sock"),
    ])
    func findsTheWebInterfaceWhereverItListens(_ address: String, _ destination: String) async throws {
        let server = try FakeServer()
        try server.add(".local/state/syncthing/config.xml", Self.configuration.replacing("127.0.0.1:8384", with: address))
        try await withClient(of: server) { _ in }
        let forward = try #require(server.state("forward"))
        #expect(forward.wholeMatch(of: /127\.0\.0\.1:\d+:(.*)\n/)?.1 == Substring(destination))
    }

    /// The server decides where that leads, and from here that would be this Mac.
    @Test func doesNotGoWhereTheServerSendsIt() async throws {
        let server = try FakeServer()
        try server.add(".local/state/syncthing/config.xml", Self.configuration)
        await #expect(throws: SyncthingError.rejected(status: 307, message: "")) { try await withClient(of: server) { try await $0.shutdown() } }
    }

    struct Problem: Error, Equatable {}

    @Test func passesOnTheErrorsOfItsCaller() async throws {
        let server = try FakeServer()
        try server.add(".local/state/syncthing/config.xml", Self.configuration)
        await #expect(throws: Problem()) { try await withClient(of: server) { _ in throw Problem() } }
        #expect(try isClosed(server))
    }

    @Test func saysSoWhenTheConnectionBreaks() async throws {
        let server = try FakeServer()
        try server.add(".local/state/syncthing/config.xml", Self.configuration)
        await #expect(throws: ServerSetupError.failed(step: .connect, message: "The connection to the server was lost.")) {
            try await withClient(of: server) { _ in
                let process = try #require(server.state("pid").flatMap { pid_t($0.trimmingCharacters(in: .newlines)) })
                kill(process, SIGKILL)
                #expect(try await server.eventually { kill(process, 0) != 0 })
                throw SyncthingError.notRunning
            }
        }
        #expect(try isClosed(server))
    }

    @Test func cancellingClosesTheTunnel() async throws {
        let server = try FakeServer()
        try server.add(".local/state/syncthing/config.xml", Self.configuration)
        let task = Task {
            try await withClient(of: server) { _ in
                try server.set("inside")
                try await Task.sleep(for: .seconds(60))
            }
        }
        #expect(try await server.eventually { server.state("inside") != nil })
        task.cancel()
        await #expect(throws: ServerSetupError.cancelled) { try await task.value }
        #expect(try isClosed(server))
    }

    @Test(arguments: [
        (nil, .failed(step: .connect, message: "Syncthing isn’t set up on this server.")),
        (configuration.replacing("enabled=\"true\"", with: "enabled=\"false\""),
         .failed(step: .configure, message: "The web interface of Syncthing is switched off on the server, and SyncBar needs it to change settings there.")),
        (configuration.replacing("127.0.0.1:8384", with: "nonsense"),
         .failed(step: .configure, message: "Syncthing on the server uses “nonsense” for its web interface, and SyncBar can’t connect to that.")),
        // Cut off. The key is in there, and must not turn up in the message.
        (String(configuration.prefix(125)), .failed(step: .configure, message: "The settings of Syncthing on the server can’t be read.")),
    ] as [(String?, ServerSetupError)])
    func explainsWhatIsMissing(_ configuration: String?, _ error: ServerSetupError) async throws {
        let server = try FakeServer()
        if let configuration { try server.add(".local/state/syncthing/config.xml", configuration) }
        var daemon = RemoteDaemon(askPassHelper: nil)
        daemon.ssh = server.ssh
        await #expect(throws: error) { try await daemon.withClient(for: server.target, mayAsk: false) { _ in } }
        #expect(try isClosed(server))
    }

    @Test func explainsWhyThereIsNoConnection() async throws {
        let server = try FakeServer()
        var daemon = RemoteDaemon(askPassHelper: nil)
        daemon.ssh = server.ssh
        try server.set("refuse", "Host key verification failed.\n")
        await #expect(throws: ServerSetupError.hostKeyRejected) { try await daemon.withClient(for: server.target, mayAsk: false) { _ in } }

        try server.unset("refuse")
        try server.add(".local/state/syncthing/config.xml", Self.configuration)
        try server.set("no-forward")
        await #expect(throws: ServerSetupError.failed(step: .connect, message: "ssh couldn’t open a tunnel to the server.")) {
            try await daemon.withClient(for: server.target, mayAsk: false) { _ in }
        }
        #expect(try isClosed(server))
        // Nobody at the far end.
        for state in ["no-forward", "forward"] { try server.unset(state) }
        try server.set("forwarded")
        await #expect(throws: ServerSetupError.failed(step: .start, message: "Syncthing isn’t running on the server.")) {
            try await daemon.withClient(for: server.target, mayAsk: false) { _ in }
        }
        #expect(try isClosed(server))

        try server.unset("forward")
        try server.set("no-tunnels")
        await #expect(throws: ServerSetupError.failed(step: .connect, message: "The server doesn’t allow tunnels. They can be switched on with “AllowTcpForwarding yes” in /etc/ssh/sshd_config.")) {
            try await daemon.withClient(for: server.target, mayAsk: false) { _ in }
        }
        #expect(try isClosed(server))
    }

    @Test func poolReusesTunnelAcrossCallsAndClosesCleanly() async throws {
        let server = try FakeServer()
        try server.add(".local/state/syncthing/config.xml", Self.configuration)
        let pool = RemoteDaemonPool(ssh: server.ssh, idleTimeout: .seconds(30))
        async let api = server.answerTunnel()
        let first = try await pool.withClient(for: server.target) { try await $0.version().version }
        let firstPID = try #require(server.state("pid"))
        let second = try await pool.withClient(for: server.target) { try await $0.version().version }
        let secondPID = try #require(server.state("pid"))
        #expect(first == "v9.1.0" && second == "v9.1.0")
        #expect(firstPID == secondPID)
        await pool.closeAll()
        #expect(try await api != nil)
        #expect(try isClosed(server))
    }
}
