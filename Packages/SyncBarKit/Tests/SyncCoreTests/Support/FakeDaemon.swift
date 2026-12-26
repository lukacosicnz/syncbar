import EngineKit
import Foundation
import Network
import ServerSetup
import SyncthingKit
@testable import SyncCore

/// A Syncthing that is played by the test. It answers on a port of its own and behaves like v2.2.0 where that
/// matters here: event IDs count from one with every start, and every change is announced.
final class FakeDaemon: @unchecked Sendable {
    typealias Object = [String: Any]

    struct Device {
        var id: DeviceID
        var name: String
        var paused = false
        var untrusted = false
    }

    static let a = Wire.serverID
    static let b = DeviceID(trusted: "P56IOI7-MZJNU2Y-IQGDREY-DM2MGTI-MGL3BXN-PQ6W5BM-TBBZ4TJ-XZWICQ2")

    private let lock = NSRecursiveLock()
    private let listener: NWListener
    let port: Int
    let home: URL

    // What a test may change, inside `edit`.
    var myID = Wire.me
    var startTime = Date.now - 3600
    var version = "v2.2.0"
    /// The one it would update itself to.
    var latest = "v2.2.0"
    var devices: [Device]
    var folders: [Object]
    var options: Object = ["maxRecvKbps": 0, "maxSendKbps": 0, "limitBandwidthInLan": true]
    var status: Object = ["state": "idle", "globalBytes": 1000, "globalFiles": 10, "errors": 0]
    var folderErrors: [Object] = []
    var completion: [DeviceID: Object] = [:]
    var need: [Object] = []
    var remoteNeed: [DeviceID: [Object]] = [:]
    /// Seconds that an answer takes, by method and path.
    var delays: [String: TimeInterval] = [:]
    /// Seconds that the next answers are on their way, by method and path. By then, they may no longer be true.
    var travels: [String: [TimeInterval]] = [:]
    /// How often a request still fails, by method, path and name of the device.
    var failures: [String: Int] = [:]
    /// As if it belonged to somebody else who has another key.
    var refusesKey = false
    /// How long it takes at most to say that nothing has happened.
    var quiet: TimeInterval = 25

    private var events: [(id: Int, json: Object)] = []
    private var lastEvent = 0
    private(set) var requests: [String] = []

    /// With one folder, `docs`, that is shared with every device. All of them are connected unless they're paused.
    init(_ names: String...) async throws {
        devices = zip([Self.a, Self.b], names).map { Device(id: $0, name: $1) }
        folders = [["id": "docs", "label": "Docs", "path": "/Users/me/Docs", "type": "sendreceive", "devices": ([Wire.me] + devices.map(\.id.rawValue)).map { ["deviceID": $0] }]]
        for device in devices { completion[device.id] = ["completion": 100, "globalBytes": 1000, "needBytes": 0, "needItems": 0, "remoteState": "valid"] }

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let states = AsyncStream<NWListener.State> { continuation in listener.stateUpdateHandler = { continuation.yield($0) } }
        let connections = AsyncStream<NWConnection> { continuation in listener.newConnectionHandler = { continuation.yield($0) } }
        listener.start(queue: .global())
        for await state in states {
            if case .failed(let error) = state { throw error }
            if state == .ready { break }
        }
        port = Int(listener.port?.rawValue ?? 0)
        home = FileManager.default.temporaryDirectory.appending(path: "FakeDaemon-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data("<configuration><gui enabled=\"true\" tls=\"false\"><address>127.0.0.1:\(port)</address><apikey>key</apikey></gui></configuration>".utf8).write(to: SyncthingConfigFile.url(inHome: home))
        Task { [weak self] in for await connection in connections { self?.serve(connection) } }
    }

    deinit {
        listener.cancel()
        try? FileManager.default.removeItem(at: home)
    }

    @discardableResult func edit<T>(_ change: (FakeDaemon) -> T) -> T { lock.withLock { change(self) } }

    func emit(_ type: String, _ data: Any) {
        lock.withLock {
            lastEvent += 1
            events.append((lastEvent, ["id": lastEvent, "globalID": lastEvent, "time": Date.now.formatted(.iso8601), "type": type, "data": data]))
        }
    }
    func summarize() { lock.withLock { emit("FolderSummary", ["folder": "docs", "summary": status]) } }

    /// Quits and comes back, as launchd or its own update make it do.
    func restart(version: String? = nil) {
        lock.withLock {
            startTime = .now
            if let version { self.version = version }
            (events, lastEvent) = ([], 0)
            emit("StartupComplete", ["myID": Wire.me])
        }
    }
    func isPaused(_ id: DeviceID) -> Bool { lock.withLock { devices.first { $0.id == id }?.paused ?? false } }
    /// Who takes part in a folder, without this Mac.
    func members(of folder: String) -> Set<String> {
        let list = lock.withLock { folders.first { $0["id"] as? String == folder }?["devices"] as? [Object] ?? [] }
        return Set(list.compactMap { $0["deviceID"] as? String }).subtracting([Wire.me])
    }

    // MARK: Answers

    private func serve(_ connection: NWConnection, _ received: Data = Data()) {
        if received.isEmpty { connection.start(queue: .global()) }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, _, _ in
            guard let self, let data else { return connection.cancel() }
            let received = received + data
            guard let end = received.firstRange(of: Data("\r\n\r\n".utf8)) else { return serve(connection, received) }
            let lines = String(decoding: received[..<end.lowerBound], as: UTF8.self).split(separator: "\r\n"), body = received[end.upperBound...]
            let length = lines.lazy.compactMap { $0.lowercased().split(separator: "content-length: ", omittingEmptySubsequences: false).dropFirst().first.flatMap { Int($0) } }.first ?? 0
            guard body.count >= length, let request = lines.first?.split(separator: " "), request.count > 1 else { return serve(connection, received) }
            let method = String(request[0]), target = String(request[1])
            let answering = Task {
                let (status, answer) = await self.answer(method, target, body)
                let id = self.lock.withLock { self.myID }
                let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nX-Syncthing-Id: \(id)\r\nContent-Type: application/json\r\nContent-Length: \(answer.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(head.utf8) + answer, completion: .contentProcessed { _ in connection.cancel() })
            }
            // Whoever hangs up no longer waits for events.
            if target.hasPrefix("/rest/events") { connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in answering.cancel() } }
        }
    }

    private func answer(_ method: String, _ target: String, _ body: Data) async -> (Int, Data) {
        guard let parts = URLComponents(string: target) else { return (400, Data()) }
        let query = Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { $1 }
        let device = query["device"].map { DeviceID(trusted: $0) }
        let (delay, isFailing) = lock.withLock {
            let what = "\(method) \(parts.path)", name = devices.first { $0.id == device }?.name, full = name.map { "\(what) \($0)" } ?? what
            requests.append(full)
            let left = failures[full] ?? 0
            failures[full] = max(0, left - 1)
            return (delays[what] ?? 0, left > 0)
        }
        if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
        if isFailing { return (500, Data("something went wrong".utf8)) }
        if lock.withLock({ refusesKey }) { return (403, Data("Forbidden".utf8)) }
        if parts.path == "/rest/events" { return (200, await events(since: Int(query["since"] ?? "") ?? 0, for: Double(query["timeout"] ?? "") ?? 0)) }
        let page = query["perpage"].flatMap { Int($0) } ?? .max
        let (response, travel) = lock.withLock {
            let what = "\(method) \(parts.path)", travel = travels[what]?.first ?? 0
            travels[what] = travels[what].map { Array($0.dropFirst()) }
            return (respond(method, parts.path, device, page, body), travel)
        }
        if travel > 0 { try? await Task.sleep(for: .seconds(travel)) }
        return response
    }

    private func events(since: Int, for timeout: Double) async -> Data {
        let end = Date.now + min(timeout, lock.withLock { quiet })
        while true {
            let new = lock.withLock { events.filter { $0.id > since }.map(\.json) }
            if !new.isEmpty || Date.now >= end || Task.isCancelled { return Self.json(new) }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func json(_ value: Any) -> Data { (try? JSONSerialization.data(withJSONObject: value)) ?? Data() }

    private func respond(_ method: String, _ path: String, _ device: DeviceID?, _ page: Int, _ body: Data) -> (Int, Data) {
        let change = (try? JSONSerialization.jsonObject(with: body)) as? Object ?? [:], name = (path as NSString).lastPathComponent
        if path.hasPrefix("/rest/config/folders/") {
            let old = folders.first { $0["id"] as? String == name }
            guard method == "PUT" || old != nil else { return (404, Data("No folder with given ID".utf8)) }
            folders.removeAll { $0["id"] as? String == name }
            if method != "DELETE" { folders.append(method == "PATCH" ? (old ?? [:]).merging(change) { $1 } : change) }
            emit("ConfigSaved", Object())
            return (200, Data())
        }
        if path.hasPrefix("/rest/config/devices/"), method == "PATCH", let index = devices.firstIndex(where: { $0.id.rawValue == name }) {
            devices[index].untrusted = change["untrusted"] as? Bool ?? devices[index].untrusted
            emit("ConfigSaved", Object())
            return (200, Data())
        }
        switch "\(method) \(path)" {
        case "GET /rest/system/status": return (200, Self.json(["myID": myID, "startTime": startTime.formatted(.iso8601), "uptime": Int(Date.now.timeIntervalSince(startTime)), "tilde": "/Users/me", "sys": 1000, "lastDialStatus": Object()]))
        case "GET /rest/system/version": return (200, Self.json(["version": version, "longVersion": version, "os": "darwin", "arch": "arm64"]))
        case "GET /rest/config":
            return (200, Self.json([
                "folders": folders,
                "devices": [["deviceID": Wire.me, "name": "Mac"]] + devices.map { ["deviceID": $0.id.rawValue, "name": $0.name, "addresses": ["tcp://203.0.113.5:22000"], "paused": $0.paused, "untrusted": $0.untrusted] as Object },
                "options": options, "gui": Object(),
            ]))
        case "GET /rest/config/restart-required": return (200, Self.json(["requiresRestart": false]))
        case "GET /rest/system/connections":
            let list = devices.map { ($0.id.rawValue, ["connected": !$0.paused, "paused": $0.paused, "address": "203.0.113.5:22000", "type": "tcp-client", "clientVersion": "v2.2.0", "startedAt": startTime.formatted(.iso8601)] as Object) }
            return (200, Self.json(["connections": Dictionary(uniqueKeysWithValues: list), "total": ["inBytesTotal": 0, "outBytesTotal": 0]]))
        case "GET /rest/cluster/pending/devices", "GET /rest/cluster/pending/folders", "GET /rest/system/discovery", "GET /rest/stats/device": return (200, Self.json(Object()))
        case "GET /rest/stats/folder": return (200, Self.json(["docs": ["lastScan": "2026-12-25T07:02:36Z"]]))
        case "GET /rest/db/status": return (200, Self.json(status))
        case "GET /rest/db/completion": return (200, Self.json(device.flatMap { completion[$0] } ?? [:]))
        case "GET /rest/folder/errors": return (200, Self.json(["folder": "docs", "errors": folderErrors]))
        case "GET /rest/db/need": return (200, Self.json(["progress": [], "queued": [], "rest": need]))
        case "GET /rest/db/remoteneed": return (200, Self.json(["files": Array((device.flatMap { remoteNeed[$0] } ?? []).prefix(page))]))
        case "GET /rest/db/ignores", "POST /rest/db/ignores": return (200, Self.json(["ignore": change["ignore"] ?? []]))
        case "GET /rest/system/upgrade": return (200, Self.json(["running": version, "latest": latest, "newer": latest != version, "majorNewer": false]))
        case "POST /rest/system/upgrade":
            // Without anything newer, it answers with nothing at all and goes on.
            if latest == version { return (200, Data()) }
            restart(version: latest)
            return (200, Self.json(["ok": "restarting"]))
        case "POST /rest/system/pause", "POST /rest/system/resume":
            guard let index = devices.firstIndex(where: { $0.id == device }) else { return (404, Data("not found".utf8)) }
            let pauses = path.hasSuffix("pause")
            guard devices[index].paused != pauses else { return (200, Data()) }
            devices[index].paused = pauses
            emit(pauses ? "DevicePaused" : "DeviceResumed", ["device": devices[index].id.rawValue])
            emit("ConfigSaved", Object())
            return (200, Data())
        case "PATCH /rest/config/options":
            options.merge(change) { $1 }
            emit("ConfigSaved", Object())
            return (200, Data())
        default: return (404, Data("404 page not found".utf8))
        }
    }
}

/// The daemon always runs. What `restart` does is up to the test.
struct FakeHost: DaemonHost {
    var daemon: FakeDaemon
    var hasEngine = true
    var onRestart: @Sendable (FakeDaemon) async throws -> Void = { $0.restart() }

    var home: URL { daemon.home }
    var binary: URL { URL(filePath: "/missing") }
    var log: URL { home.appending(path: "log.txt") }
    func prepare() {}
    func program(_ management: EngineInfo.Management) -> URL? { nil }
    func isInstalled() -> Bool { hasEngine }
    func existingEngine() -> ExistingEngine? { nil }
    func status(_ management: EngineInfo.Management) async -> LaunchAgentStatus { .running(pid: 1) }
    func start(_ management: EngineInfo.Management) async throws {}
    func stop(_ management: EngineInfo.Management) async throws {}
    func restart(_ management: EngineInfo.Management) async throws { try await onRestart(daemon) }
    func install(progress: @escaping @Sendable (InstallStep) -> Void) async throws {}
    func installedVersion() -> String? { nil }
    func diagnosis() -> EngineLogDiagnosis? { nil }
    func binaryProblem() -> String? { nil }
    func moveToFreePort() -> Int { 0 }
    func resetIndex() async throws {}
    func remove() async throws {}
    func logTail(lines: Int) -> String { "" }
}

struct FakeProvisioner: ServerProvisioner {
    var daemons: [String: FakeDaemon] = [:]
    var onWithDaemon: (@Sendable (SSHTarget) -> Void)?

    func hosts() -> [SSHHost] { [] }
    func setUp(_ request: ServerSetupRequest) -> AsyncThrowingStream<ServerSetupEvent, any Error> { AsyncThrowingStream { $0.finish() } }
    func manualCommands(_ request: ServerSetupRequest) -> String { "" }
    func undoSetUp(of target: SSHTarget, on server: DeviceID, for mac: DeviceID?) -> AsyncThrowingStream<ServerSetupEvent, any Error> { AsyncThrowingStream { $0.finish() } }
    func health(of target: SSHTarget) -> AsyncThrowingStream<ServerHealth, any Error> { AsyncThrowingStream { $0.finish() } }
    func withDaemon<T: Sendable>(on target: SSHTarget, mayAsk: Bool, _ body: @escaping @Sendable (SyncthingClient) async throws -> T) async throws -> T {
        onWithDaemon?(target)
        guard let daemon = daemons[target.destination], let url = URL(string: "http://127.0.0.1:\(daemon.port)") else { throw CancellationError() }
        return try await body(SyncthingClient(endpoint: SyncthingEndpoint(url: url, apiKey: "key")))
    }
}

/// Everything a session has published.
actor Watcher {
    private(set) var seen: [SyncSnapshot] = []
    func follow(_ session: SyncSession) { Task { for await snapshot in await session.snapshots() { self.note(snapshot) } } }
    private func note(_ snapshot: SyncSnapshot) { seen.append(snapshot) }
    func clear() { seen = [] }
    var headlines: [String] { seen.map(\.headline).reduce(into: []) { if $0.last != $1 { $0.append($1) } } }
}

struct GaveUp: Error, CustomStringConvertible { var description: String }

func waitUntil(_ what: String, within seconds: Double = 15, _ condition: @Sendable () async -> Bool) async throws {
    let end = Date.now + seconds
    while Date.now < end {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw GaveUp(description: "gave up waiting until \(what)")
}
