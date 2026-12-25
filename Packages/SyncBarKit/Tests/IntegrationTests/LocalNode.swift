import EngineKit
import Foundation
import ServerSetup
import SyncthingKit
import Testing
@testable import SyncCore

/// These tests run real Syncthing processes, so they need a binary:
/// `SYNCBAR_TEST_SYNCTHING=/path/to/syncthing swift test --filter IntegrationTests`.
/// Every node lives in a temporary folder and only listens and talks on loopback.
let syncthingBinary = ProcessInfo.processInfo.environment["SYNCBAR_TEST_SYNCTHING"].map { URL(filePath: $0) }

/// One Syncthing with a home, keys and ports of its own.
actor LocalNode {
    nonisolated let name: String
    nonisolated let home: URL
    /// Where folders offered by others end up.
    nonisolated let files: URL
    nonisolated let id: DeviceID
    nonisolated let syncPort: Int
    nonisolated let guiPort: Int
    private var process: Process?

    nonisolated var client: SyncthingClient {
        SyncthingClient(endpoint: SyncthingEndpoint(url: URL(string: "http://127.0.0.1:\(guiPort)")!, apiKey: "key-\(name)"))
    }
    nonisolated var address: String { "tcp://127.0.0.1:\(syncPort)" }

    init(_ name: String, in directory: URL) throws {
        self.name = name
        home = directory.appending(path: name)
        files = directory.appending(path: name + "-files")
        (guiPort, syncPort) = (Self.freePort(), Self.freePort())
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try Self.run(["generate", "--home=\(home.path)", "--no-port-probing"])

        let url = SyncthingConfigFile.url(inHome: home)
        let document = try XMLDocument(contentsOf: url)
        let root = try #require(document.rootElement())
        func set(_ parent: String, _ values: [String: String]) {
            for element in (try? root.nodes(forXPath: parent)) ?? [] {
                guard let element = element as? XMLElement else { continue }
                for (key, value) in values {
                    if let child = element.elements(forName: key).first { child.stringValue = value } else { element.addChild(XMLElement(name: key, stringValue: value)) }
                }
            }
        }
        set("options", ["listenAddress": "tcp://127.0.0.1:\(syncPort)", "globalAnnounceEnabled": "false", "localAnnounceEnabled": "false", "relaysEnabled": "false", "natEnabled": "false",
                        "startBrowser": "false", "crashReportingEnabled": "false", "urAccepted": "-1", "autoUpgradeIntervalH": "0", "stunServer": "", "progressUpdateIntervalS": "1", "reconnectionIntervalS": "3"])
        set("gui", ["address": "127.0.0.1:\(guiPort)", "apikey": "key-\(name)"])
        let device = try #require(root.elements(forName: "device").first)
        device.attribute(forName: "name")?.stringValue = name
        id = DeviceID(trusted: device.attribute(forName: "id")?.stringValue ?? "")
        for folder in (try? root.nodes(forXPath: "defaults/folder")) ?? [] {
            guard let folder = folder as? XMLElement else { continue }
            folder.attribute(forName: "path")?.stringValue = files.path
            folder.attribute(forName: "fsWatcherDelayS")?.stringValue = "1"
        }
        try document.xmlData.write(to: url)
    }

    func start() async throws {
        guard process == nil else { return }
        let process = Process()
        process.executableURL = syncthingBinary
        process.arguments = ["serve", "--home=\(home.path)", "--no-browser", "--no-restart"]
        process.environment = ["HOME": home.path, "STNOUPGRADE": "1"]
        let log = home.appending(path: "log.txt")
        if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        self.process = process
        try await eventually("\(name) answers") { (try? await self.client.status()) != nil }
    }

    func stop(_ signal: Int32 = SIGTERM) async {
        guard let process else { return }
        self.process = nil
        // Syncthing is two processes, one that watches and one that works. Only a signal that can be handled gets
        // passed on; after others the worker would live on until it has something to log.
        let workers = signal == SIGKILL ? Self.children(of: process.processIdentifier) : []
        if process.isRunning { kill(process.processIdentifier, signal) }
        for worker in workers { kill(worker, signal) }
        for _ in 0..<150 where process.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    /// What the setup script does on a server.
    nonisolated func cli(_ arguments: String...) throws { try Self.run(["cli", "--home=\(home.path)"] + arguments) }

    var isRunning: Bool { process?.isRunning ?? false }
    var pid: Int32? { process.flatMap { $0.isRunning ? $0.processIdentifier : nil } }
    /// Forget a process that ended by itself.
    func reap() { if process?.isRunning == false { process = nil } }

    /// Trusts another node, the way a server that was set up by the app trusts the Mac.
    func trust(_ other: LocalNode, autoAccept: Bool = true, introducer: Bool = false, untrusted: Bool = false) async throws {
        try await client.putDevice(other.id, ["deviceID": .string(other.id.rawValue), "name": .string(other.name), "addresses": [.string(other.address)],
                                              "autoAcceptFolders": .bool(autoAccept), "introducer": .bool(introducer), "untrusted": .bool(untrusted)])
    }

    nonisolated func file(_ path: String) -> URL { files.appending(path: path) }

    /// Syncthing keeps several connections with a device. The later ones are for data only.
    nonisolated func connections(with other: LocalNode) async throws -> Int {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(guiPort)/rest/system/connections")!)
        request.setValue("key-\(name)", forHTTPHeaderField: "X-API-Key")
        let answer = try JSONSerialization.jsonObject(with: try await URLSession.shared.data(for: request).0) as? [String: Any]
        let connection = (answer?["connections"] as? [String: Any])?[other.id.rawValue] as? [String: Any]
        return connection?["connected"] as? Bool == true ? 1 + ((connection?["secondary"] as? [Any])?.count ?? 0) : 0
    }

    private static func run(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = syncthingBinary
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    private static func children(of parent: Int32) -> [Int32] {
        var list = [Int32](repeating: 0, count: 64)
        let count = proc_listchildpids(parent, &list, Int32(list.count * MemoryLayout<Int32>.size))
        return Array(list.prefix(max(0, Int(count))))
    }

    private static func freePort() -> Int {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        return withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(descriptor, $0, length)
                _ = getsockname(descriptor, $0, &length)
            }
            return Int(UInt16(bigEndian: $0.pointee.sin_port))
        }
    }
}

/// Lets a session control a node the way it controls launchd.
struct NodeHost: DaemonHost {
    var node: LocalNode
    var installed = true

    var home: URL { node.home }
    var binary: URL { syncthingBinary ?? URL(filePath: "/missing") }
    var log: URL { node.home.appending(path: "log.txt") }
    func prepare() {}
    func program(_ management: EngineInfo.Management) -> URL? { syncthingBinary }
    func isInstalled() -> Bool { installed }
    func existingEngine() -> ExistingEngine? { nil }
    func status(_ management: EngineInfo.Management) async -> LaunchAgentStatus {
        guard installed else { return .notInstalled }
        if let pid = await node.pid { return .running(pid: pid) }
        await node.reap()
        return .notLoaded
    }
    func start(_ management: EngineInfo.Management) async throws {
        await node.reap()
        try await node.start()
    }
    func stop(_ management: EngineInfo.Management) async throws { await node.stop() }
    func restart(_ management: EngineInfo.Management) async throws {
        await node.stop()
        try await node.start()
    }
    func install(progress: @escaping @Sendable (InstallStep) -> Void) async throws {}
    func installedVersion() -> String? { nil }
    func diagnosis() -> EngineLogDiagnosis? { nil }
    func binaryProblem() -> String? { nil }
    func moveToFreePort() -> Int { 0 }
    func resetIndex() async throws {}
    func remove() async throws {}
    func logTail(lines: Int) -> String { (try? String(contentsOf: log, encoding: .utf8)).map { $0.split(separator: "\n").suffix(lines).joined(separator: "\n") } ?? "" }
}

/// Stands in for ssh: a server's "address" is the name of its node.
struct NodeProvisioner: ServerProvisioner {
    var nodes: [LocalNode] = []
    /// What a login has to wait for.
    var login: @Sendable () async -> Void = {}
    func hosts() -> [SSHHost] { [] }
    func setUp(_ request: ServerSetupRequest) -> AsyncThrowingStream<ServerSetupEvent, any Error> { AsyncThrowingStream { $0.finish() } }
    func manualCommands(_ request: ServerSetupRequest) -> String { "" }
    func undoSetUp(of target: SSHTarget, on server: DeviceID, for mac: DeviceID?) -> AsyncThrowingStream<ServerSetupEvent, any Error> { AsyncThrowingStream { $0.finish() } }
    func health(of target: SSHTarget) -> AsyncThrowingStream<ServerHealth, any Error> { AsyncThrowingStream { $0.finish() } }
    func withDaemon<T: Sendable>(on target: SSHTarget, mayAsk: Bool, _ body: @escaping @Sendable (SyncthingClient) async throws -> T) async throws -> T {
        guard let node = nodes.first(where: { $0.name == target.destination }) else { throw ServerSetupError.unreachable(target.destination) }
        await login()
        return try await body(node.client)
    }
}

struct TimedOut: Error, CustomStringConvertible { var description: String }

/// Polls until `condition` holds.
func eventually(_ what: String, within seconds: Double = 40, _ condition: @Sendable () async throws -> Bool) async throws {
    let end = Date.now + seconds
    while Date.now < end {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(150))
    }
    throw TimedOut(description: "gave up waiting until \(what)")
}

extension SyncSession {
    /// Follows the published snapshots until one satisfies `condition`.
    @discardableResult
    nonisolated func wait(_ what: String, within seconds: Double = 40, _ condition: @escaping @Sendable (SyncSnapshot) -> Bool) async throws -> SyncSnapshot {
        try await withThrowingTaskGroup(of: SyncSnapshot?.self) { group in
            group.addTask {
                for await snapshot in await self.snapshots() where condition(snapshot) { return snapshot }
                return nil
            }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                return nil
            }
            defer { group.cancelAll() }
            if let snapshot = try await group.next() ?? nil { return snapshot }
            let last = await self.makeSnapshot()
            throw TimedOut(description: "gave up waiting until \(what); status \(last.status), problems \(last.problems), servers \(last.servers.map(\.link)), folders \(last.folders.map(\.state))")
        }
    }
}

/// Lets a few labs run side by side. All at once would mean dozens of daemons fighting over the processor,
/// and timings that say nothing.
private actor Slots {
    private var free: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []
    init(_ count: Int) { free = count }
    func take() async {
        if free > 0 { free -= 1 } else { await withCheckedContinuation { waiting.append($0) } }
    }
    func give() {
        if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() }
    }
}

/// A Mac and as many servers as a test needs, removed afterwards.
struct Lab {
    private static let slots = Slots(8)
    let directory: URL
    var nodes: [LocalNode] = []

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "syncbar-lab-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    static func run(_ names: [String], _ body: ([LocalNode], URL) async throws -> Void) async throws {
        await slots.take()
        defer { Task { await slots.give() } }
        var lab = try Lab()
        do {
            for name in names {
                let node = try LocalNode(name, in: lab.directory)
                lab.nodes.append(node)
                try await node.start()
            }
            try await body(lab.nodes, lab.directory)
        } catch {
            for node in lab.nodes {
                let log = (try? String(contentsOf: node.home.appending(path: "log.txt"), encoding: .utf8)) ?? ""
                print("---- \(node.name)\n" + log.split(separator: "\n").suffix(25).joined(separator: "\n"))
            }
            await lab.cleanUp()
            throw error
        }
        await lab.cleanUp()
    }

    private func cleanUp() async {
        for node in nodes { await node.stop() }
        try? FileManager.default.removeItem(at: directory)
    }
}

extension URL {
    func write(_ text: String) throws {
        try FileManager.default.createDirectory(at: deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: self)
    }
    var text: String? { try? String(contentsOf: self, encoding: .utf8) }
    var exists: Bool { FileManager.default.fileExists(atPath: path) }
}

extension SyncSession {
    /// The real Trash belongs to whoever runs the tests.
    func useTrash(_ folder: URL) {
        discard = { url in
            let place = folder.appending(path: url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: place)
            return place
        }
    }
}
