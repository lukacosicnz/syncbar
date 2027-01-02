import EngineKit
import Foundation
import ServerSetup
import SyncthingKit

/// A pretend daemon. Actions change the snapshot after a short delay, so every screen can be used and
/// photographed without touching a real Syncthing.
public actor DemoService: SyncService {
    private var current: SyncSnapshot
    private var continuations: [UUID: AsyncStream<SyncSnapshot>.Continuation] = [:]
    private var patterns: [String: [String]] = [:]
    private let isAnimated: Bool
    private var animation: Task<Void, Never>?
    /// What was being copied when syncing was paused.
    private var interruptedFiles: [FileTransfer] = []

    /// - Parameter animated: keeps speeds and progress moving; leave off for reproducible screenshots.
    public init(_ scenario: DemoScenario, animated: Bool = false) {
        current = scenario.snapshot()
        isAnimated = animated
    }

    public var snapshot: SyncSnapshot { current }

    public func snapshots() -> AsyncStream<SyncSnapshot> {
        if isAnimated, animation == nil {
            animation = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self else { return }
                    await self.tick()
                }
            }
        }
        let (stream, continuation) = AsyncStream.makeStream(of: SyncSnapshot.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuations[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.forget(id) } }
        continuation.yield(current)
        return stream
    }

    private func forget(_ id: UUID) { continuations[id] = nil }

    private func update(after delay: Duration = .milliseconds(350), _ change: (inout SyncSnapshot) -> Void) async {
        try? await Task.sleep(for: delay)
        change(&current)
        current.status = current.resolvedStatus()
        for continuation in continuations.values { continuation.yield(current) }
    }

    private func tick() async {
        guard current.status == .syncing || !current.transfer.history.isEmpty else { return }
        await update(after: .zero) { s in
            guard s.status == .syncing else {
                s.transfer.downloadRate = 0
                s.transfer.uploadRate = 0
                s.transfer.history = s.transfer.history.suffix(119) + [RateSample(time: .now, download: 0, upload: 0)]
                return
            }
            let t = Date.now.timeIntervalSinceReferenceDate
            let isDownload = s.transfer.downloadRemaining > 0
            let main = 15e6 + 3e6 * sin(t / 6) + 1.6e6 * sin(t / 2.1), side = 1e6 + 0.5e6 * sin(t / 4)
            s.transfer.downloadRate = isDownload ? main : side
            s.transfer.uploadRate = isDownload ? side : main
            s.transfer.history = s.transfer.history.suffix(119) + [RateSample(time: .now, download: s.transfer.downloadRate, upload: s.transfer.uploadRate)]
            let left = max(0, s.transfer.bytesRemaining - Int64(main))
            s.transfer.downloadRemaining = isDownload ? left : 0
            s.transfer.uploadRemaining = isDownload ? 0 : left
            s.transfer.itemsRemaining = Int(left / 5_500_000)
            s.transfer.progress = 1 - Double(left) / 2_070_000_000
            s.transfer.timeRemaining = Double(left) / main
            for index in s.folders.indices where s.folders[index].state == .syncing {
                s.folders[index].neededBytes = s.transfer.downloadRemaining
                s.folders[index].outgoingBytes = s.transfer.uploadRemaining
                if left == 0 { s.folders[index].state = .upToDate }
            }
            for index in s.transfer.activeFiles.indices {
                let file = s.transfer.activeFiles[index]
                s.transfer.activeFiles[index].bytesDone = (file.bytesDone + Int64(main / 2)) % max(1, file.bytesTotal)
            }
        }
    }

    private static func steps<Element: Sendable>(_ values: [(Element, Duration)], finally: @escaping @Sendable () async -> Void = {}) -> AsyncThrowingStream<Element, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                for (value, delay) in values {
                    try await Task.sleep(for: delay)
                    continuation.yield(value)
                }
                await finally()
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: SyncService

    public func setAutomaticGitHandoff(folderID: String, enabled: Bool) async throws {
        await update { snapshot in
            snapshot.gitAutomation[folderID, default: .init()].isEnabled = enabled
            snapshot.gitAutomation[folderID]?.createsCheckouts = enabled
            if !enabled { snapshot.gitAutomation[folderID]?.skipped = [:] }
        }
    }

    public func setGitCheckoutCreation(folderID: String, enabled: Bool) async throws {
        await update { snapshot in
            snapshot.gitAutomation[folderID]?.createsCheckouts = enabled
        }
    }

    public func setGitAutoMerge(_ handoff: GitHandoff, enabled: Bool) async throws {
        await update { snapshot in
            if let i = snapshot.gitHandoffs.firstIndex(where: { $0.handoff == handoff }) {
                snapshot.gitHandoffs[i].autoMerge = enabled
            }
        }
    }

    public func checkAllGitHandoffs(folderID: String) async throws {
        await update { snapshot in
            for index in snapshot.gitHandoffs.indices where snapshot.gitHandoffs[index].handoff.folderID == folderID {
                snapshot.gitHandoffs[index].checkedAt = .now
            }
        }
    }

    public func enableGitHandoff(_ handoff: GitHandoff) async throws {
        await update { snapshot in
            snapshot.gitAutomation[handoff.folderID]?.excluded.removeAll { $0 == handoff.path }
            snapshot.gitAutomation[handoff.folderID]?.skipped[handoff.path] = nil
            snapshot.gitHandoffs.append(.demo(handoff))
        }
    }
    public func disableGitHandoff(_ handoff: GitHandoff) async throws {
        await update { snapshot in
            snapshot.gitHandoffs.removeAll { $0.handoff == handoff }
            snapshot.gitAutomation[handoff.folderID]?.skipped[handoff.path] = nil
            snapshot.gitAutomation[handoff.folderID, default: .init()].excluded.append(handoff.path)
        }
    }
    public func checkGitHandoff(_ handoff: GitHandoff) async throws {
        await update { snapshot in
            if let i = snapshot.gitHandoffs.firstIndex(where: { $0.handoff == handoff }) { snapshot.gitHandoffs[i].checkedAt = .now }
        }
    }

    public func resolveGitBranch(_ review: GitBranchReview, updating destination: GitBranchReview.Destination?,
                                 worktree: GitWorktreeResolution = .none, in handoff: GitHandoff) async throws {
        await update { snapshot in
            if let i = snapshot.gitHandoffs.firstIndex(where: { $0.handoff == handoff && $0.reviews.contains(review) }) {
                snapshot.gitHandoffs[i] = .demo(handoff)
            }
        }
    }

    public func apply(_ settings: AppSettings) async {
        await update(after: .zero) { $0.isSlowModeActive = settings.slowMode.isActive(at: .now) }
    }
    public func setAttentive(_ isAttentive: Bool) {}
    public func existingEngine() -> ExistingEngine? { nil }
    public func installEngine() -> AsyncThrowingStream<InstallStep, any Error> {
        let download = (1...20).map { (InstallStep.downloading(received: Int64($0) * 1_444_500, total: 28_890_000), Duration.milliseconds(90)) }
        return Self.steps([(.lookingUpRelease, .zero)] + download + [(.verifying, .milliseconds(200)), (.installing, .milliseconds(500)), (.starting, .milliseconds(400))]) { [weak self] in
            await self?.update { s in s = DemoScenario.noServer.snapshot() }
        }
    }
    public func startEngine() async throws {
        await update { $0.engine.phase = .starting }
        await update(after: .seconds(1)) { $0 = DemoScenario.upToDate.snapshot() }
    }
    public func stopEngine() async throws { await update { $0 = DemoScenario.stopped.snapshot() } }
    public func restartEngine() async throws { try await startEngine() }
    public func moveEngineToFreePort() async throws { try await startEngine() }
    public func setEngineOptions(_ options: EngineOptions) async throws { await update { $0.options = options } }
    public func checkForEngineUpdate() async throws { await update(after: .seconds(1)) { $0.engine.update = .upToDate(checkedAt: .now) } }
    public func installEngineUpdate() async throws { await update { $0.engine.update = .upToDate(checkedAt: .now) } }
    public func resetIndex() async throws { try await startEngine() }
    public func removeEngine() async throws { await update { $0 = DemoScenario.notInstalled.snapshot() } }
    public func engineLog(lines: Int) -> String {
        """
        2026-12-25 20:02:35 INF syncthing v2.2.0 "Hafnium Hornet" (go1.27.4 darwin-arm64)
        2026-12-25 20:02:35 INF Calculated our device ID (device=MITNKHL)
        2026-12-25 20:02:35 INF GUI and API listening (address=127.0.0.1:8384)
        2026-12-25 20:02:36 INF QUIC listener starting (address=[::]:22000)
        2026-12-25 20:02:36 INF TCP listener starting (address=[::]:22000)
        2026-12-25 20:02:41 INF Established secure connection (device=CLV65TA type=quic-client)
        2026-12-25 20:02:41 WRN Dialing device failed (device=N25L3X7 error="i/o timeout")
        """
    }
    public func diagnostics() -> String { "SyncBar demo\nStatus: \(current.headline)" }
    public func gitHandoffAIPrompt(folderID: String, path: String?) -> String {
        let target = path.map { $0.isEmpty ? folderID : $0 } ?? "all outstanding repositories in \(folderID)"
        return "Help me resolve the SyncBar Git Handoff issue for \(target)."
    }

    public func pause(until date: Date?) async throws {
        await update { s in
            s.pause = PauseState(reason: .user, until: date)
            for index in s.servers.indices { s.servers[index].link = .paused }
            interruptedFiles = s.transfer.activeFiles
            s.transfer.activeFiles = []
        }
    }
    public func resume() async throws {
        await update { s in
            s.pause = nil
            let connected = DemoScenario.upToDate.snapshot().servers[0].link
            for index in s.servers.indices { s.servers[index].link = connected }
            s.transfer.activeFiles = interruptedFiles
        }
    }
    public func rescan(folderID: String?) async throws {
        await update { s in for index in s.folders.indices where folderID == nil || s.folders[index].id == folderID { s.folders[index].state = .scanning(progress: nil) } }
        await update(after: .seconds(1)) { s in for index in s.folders.indices { if case .scanning = s.folders[index].state { s.folders[index].state = .upToDate } } }
    }

    public func addFolder(_ draft: FolderDraft) async throws {
        await update { s in
            let untrusted = Set(s.servers.filter(\.isUntrusted).map(\.id))
            var folder = Folder(id: draft.id ?? UUID().uuidString.prefix(10).lowercased(), label: draft.label, path: draft.path, direction: draft.direction, sharedWith: Array(draft.serverIDs), encryptedFor: draft.serverIDs.intersection(untrusted), configuration: draft.settings)
            folder.lastScan = .now
            s.folders.append(folder)
        }
    }
    public func updateFolder(_ draft: FolderDraft) async throws {
        await update { s in
            guard let index = s.folders.firstIndex(where: { $0.id == draft.id }) else { return }
            s.folders[index].label = draft.label
            s.folders[index].direction = draft.direction
            s.folders[index].sharedWith = Array(draft.serverIDs)
            s.folders[index].encryptedFor = draft.serverIDs.intersection(Set(s.servers.filter(\.isUntrusted).map(\.id)))
            s.folders[index].configuration = draft.settings
        }
    }
    public func removeFolder(_ id: String) async throws { await update { $0.folders.removeAll { $0.id == id } } }
    public func setFolder(_ id: String, paused: Bool) async throws {
        await update { s in
            guard let index = s.folders.firstIndex(where: { $0.id == id }) else { return }
            s.folders[index].isPaused = paused
            s.folders[index].state = paused ? .paused : .upToDate
        }
    }
    public func moveFolder(_ id: String, to path: String) async throws { try await fix(id) }
    public func restoreMarker(_ folderID: String) async throws { try await fix(folderID) }
    public func revertLocalChanges(_ folderID: String) async throws { try await fix(folderID) }
    public func overrideServerChanges(_ folderID: String) async throws { try await fix(folderID) }
    private func fix(_ id: String) async throws {
        await update { s in
            if let index = s.folders.firstIndex(where: { $0.id == id }) { s.folders[index].state = .upToDate }
            s.problems.removeAll { $0.id.hasSuffix(":" + id) }
        }
    }
    public func ignorePatterns(_ folderID: String) -> [String] { patterns[folderID] ?? IgnorePreset.macOS.patterns + ["", "// Large renders", "/exports/**/*.mov"] }
    public func setIgnorePatterns(_ folderID: String, _ patterns: [String]) async throws {
        if let bad = patterns.first(where: { $0.contains("[") && !$0.contains("]") }) {
            throw SyncthingError.rejected(status: 200, message: "invalid pattern \"\(bad)\" in ignore file: parse error: unexpected end of input")
        }
        self.patterns[folderID] = patterns
    }
    public func failedItems(_ folderID: String?) -> [FailedItem] {
        guard current.folders.contains(where: { $0.failedItems > 0 && (folderID == nil || $0.id == folderID) }) else { return [] }
        return [
            FailedItem(folderID: "projects", path: "site/Assets/Logo.svg", reason: "A file with the same name but different capitalization already exists.", cause: .sameNameInOtherCase),
            FailedItem(folderID: "projects", path: "api/.env.local", reason: "Permission denied.", cause: .noPermission),
            FailedItem(folderID: "projects", path: "api/tmp/socket", reason: "This kind of file can’t be synced."),
        ]
    }
    public func folders(on server: DeviceID, mayAsk: Bool) async throws -> [ServerFolder] {
        try? await Task.sleep(for: .milliseconds(400))
        guard let server = current.server(server) else { return [] }
        let shared = current.folders.filter { $0.sharedWith.contains(server.id) }.map { ServerFolder(id: $0.id, name: $0.name, path: "~/Sync/\($0.name)", isEncrypted: $0.encryptedFor.contains(server.id)) }
        guard !server.isUntrusted, current.folder("recipes") == nil else { return shared }
        return shared + [ServerFolder(id: "recipes", name: "Recipes", path: "~/Sync/Recipes")]
    }
    public func failedItems(on server: DeviceID) async throws -> [FailedItem] {
        try? await Task.sleep(for: .milliseconds(300))
        return current.problems.contains { if case .itemsNotTaken(_, _, server, _, _, false, .unknown) = $0 { true } else { false } }
            ? [FailedItem(folderID: "documents", path: "Contracts/Lease.pdf", reason: "Not enough free disk space.", cause: .diskFull)] : []
    }
    public func sendAgain(_ folderID: String, to server: DeviceID) async throws { await update { $0.problems.removeAll { $0.id == "not-taken:\(folderID):\(server)" } } }
    public func encryptionPassword(_ folderID: String) -> String? {
        current.folder(folderID)?.encryptedFor.isEmpty == false ? "h7kqp-2mzra-xw5td-9cnfe-u3bys-64gjv" : nil
    }
    public func pendingItems(limit: Int) -> [PendingItem] {
        if let server = current.servers.first(where: { $0.pendingItems > 0 }), server.pendingItems < 10 {
            return ["Contracts/Lease.pdf", "Finance/Budget 2027.numbers", "Finance/Taxes 2026.pdf", "Notes/Ideas.md", "Travel/Itinerary.pages", "Travel/Tickets.pdf"].prefix(server.pendingItems).enumerated().map {
                PendingItem(folderID: "documents", path: $1, bytes: server.pendingBytes / Int64(server.pendingItems) + Int64($0) * 91_337, isDeletion: false, destination: server.id)
            }
        }
        guard current.transfer.isActive else { return [] }
        let toMac = current.transfer.downloadRemaining > 0
        return (0..<min(limit, 40)).map {
            PendingItem(folderID: "photos", path: "2026/Road Trip/IMG_\(4823 + $0).heic", bytes: Int64(2_400_000 + $0 * 91_337), isDeletion: false, destination: toMac ? nil : DemoScenario.serverID)
        }
    }
    public func conflicts() -> [ConflictedFile] {
        current.activity.compactMap { item in
            guard item.kind == .conflict, let parsed = ConflictedFile.parse(item.path) else { return nil }
            return ConflictedFile(folderID: item.folderID, folderName: item.folderName, path: parsed.original, conflictPath: item.path,
                                  current: .init(changedAt: item.time.addingTimeInterval(-100), device: "homeserver", bytes: 4200),
                                  other: .init(changedAt: item.time.addingTimeInterval(-1600), device: "MacBook Pro", bytes: 3700))
        }
    }
    public func resolve(_ conflict: ConflictedFile, _ choice: ConflictChoice) async throws {
        await update { $0.activity.removeAll { $0.folderID == conflict.folderID && $0.path == conflict.conflictPath } }
    }

    public func addServer(_ draft: ServerDraft) async throws {
        await update { $0.servers.append(Server(id: draft.id, name: draft.name, link: .connecting, addresses: draft.addresses.isEmpty ? ["dynamic"] : draft.addresses, isUntrusted: draft.isUntrusted, hasLogin: true)) }
        let connected = DemoScenario.upToDate.snapshot().servers[0].link
        await update(after: .seconds(2)) { s in if let index = s.servers.firstIndex(where: { $0.id == draft.id }) { s.servers[index].link = connected } }
    }
    public func updateServer(_ draft: ServerDraft) async throws {
        await update { s in
            guard let index = s.servers.firstIndex(where: { $0.id == draft.id }) else { return }
            s.servers[index].name = draft.name
            s.servers[index].addresses = draft.addresses
            s.servers[index].limits = draft.limits
            s.servers[index].acceptsFoldersAutomatically = draft.acceptsFoldersAutomatically
            s.servers[index].compression = draft.compression
            s.servers[index].isUntrusted = draft.isUntrusted
        }
    }
    public func removeServer(_ id: DeviceID, undoingSetUp: Bool) async throws { await update(after: .seconds(undoingSetUp ? 2 : 0.35)) { $0.servers.removeAll { $0.id == id } } }
    public func setServer(_ id: DeviceID, paused: Bool) async throws {
        let connected = DemoScenario.upToDate.snapshot().servers[0].link
        await update { s in if let index = s.servers.firstIndex(where: { $0.id == id }) { s.servers[index].link = paused ? .paused : connected } }
    }
    public func reconnect(_ id: DeviceID) async throws {
        await update { s in if let index = s.servers.firstIndex(where: { $0.id == id }) { s.servers[index].link = .connecting } }
    }
    public func approveThisMac(on server: DeviceID) async throws {
        try await reconnect(server)
        try await setServer(server, paused: false)
        await update { s in s.problems.removeAll { if case .serverUnreachable(server, _, _, _) = $0 { true } else { false } } }
    }
    public func sshHosts() -> [SSHHost] { [SSHHost(alias: "homeserver", hostName: "203.0.113.5", user: "sam"), SSHHost(alias: "backup-box", hostName: "backup.example.com", user: "root")] }
    public func setUpServer(_ request: ServerSetupRequest) -> AsyncThrowingStream<ServerSetupEvent, any Error> {
        if request.target.destination.contains("fail") {
            return AsyncThrowingStream { $0.yield(.began(.connect)); $0.finish(throwing: ServerSetupError.loginFailed) }
        }
        let result = ServerSetupResult(deviceID: DemoScenario.serverID, name: "homeserver", syncthingVersion: "v2.2.0", addresses: ["tcp://203.0.113.5:22000", "dynamic"], baseDirectory: request.baseDirectory, installedSyncthing: true)
        return Self.steps([
            (.began(.connect), .zero), (.finished(.connect, detail: "Ubuntu 26.04, x86-64"), .milliseconds(900)),
            (.began(.install), .zero), (.log("Downloading syncthing-linux-amd64-v2.2.0.tar.gz"), .milliseconds(100)), (.finished(.install, detail: "Syncthing 2.2.0"), .milliseconds(1400)),
            (.began(.configure), .zero), (.finished(.configure, detail: "Starts with the server"), .milliseconds(500)),
            (.began(.start), .zero), (.finished(.start, detail: nil), .milliseconds(900)),
            (.began(.pair), .zero), (.finished(.pair, detail: "Trusts this Mac"), .milliseconds(500)), (.completed(result), .milliseconds(150)),
        ])
    }
    public func manualServerCommands(_ request: ServerSetupRequest) -> String { "# Run on the server\ncurl -fsSL https://…\nsyncthing cli config devices add --device-id \(request.macID)" }

    private var linkedByHand: Set<String> = []
    private var logins: [DeviceID: SSHTarget?] = [:]
    public func serverLinks() async -> [ServerLink] {
        try? await Task.sleep(for: .milliseconds(500))
        var links: [ServerLink] = []
        for (index, first) in current.servers.enumerated() {
            for second in current.servers.dropFirst(index + 1) {
                let common = current.folders.filter { $0.sharedWith.contains(first.id) && $0.sharedWith.contains(second.id) }
                guard !common.isEmpty else { continue }
                var link = ServerLink(first.id, second.id, state: .connected)
                if first.isUntrusted || second.isUntrusted, !linkedByHand.contains(link.id) { link.state = .incomplete(folders: common.map(\.name)) }
                links.append(link)
            }
        }
        return links
    }
    public func connectServers(_ link: ServerLink, targets: [DeviceID: SSHTarget]) async throws {
        try await Task.sleep(for: .seconds(1.2))
        linkedByHand.insert(link.id)
    }
    public func sshTarget(for server: DeviceID) -> SSHTarget? { logins[server, default: SSHTarget(destination: "sam@" + (current.server(server)?.name ?? "server"))] }
    public func setSSHTarget(_ target: SSHTarget?, for server: DeviceID) async throws {
        try await Task.sleep(for: .seconds(target == nil ? 0 : 0.8))
        logins.updateValue(target, forKey: server)
        await update { s in if let index = s.servers.firstIndex(where: { $0.id == server }) { s.servers[index].hasLogin = target != nil } }
    }
    public func health(of server: DeviceID) -> AsyncThrowingStream<ServerHealth, any Error>? {
        guard sshTarget(for: server) != nil else { return nil }
        // Switched off, as far as anybody can tell.
        if case .offline(let reason) = current.server(server)?.link, reason != .notAccepted { return AsyncThrowingStream { throw ActionError("The server can’t be reached.") } }
        let isAnimated = isAnimated, isRented = current.server(server)?.isUntrusted == true, gigabyte = Double(1 << 30)
        return AsyncThrowingStream { continuation in
            let task = Task {
                for step in 0... {
                    try? await Task.sleep(for: .seconds(step == 0 ? 0.3 : step == 1 ? 1 : 3))
                    guard !Task.isCancelled else { return }
                    let load = step == 0 && isAnimated ? nil : [0.12, 0.14, 0.11, 0.09, 0.13][step % 5], used = [2.3, 2.3, 2.4][step % 3]
                    continuation.yield(isRented ? ServerHealth(processor: load.map { $0 / 3 }, memoryUsed: 412 << 20, memoryTotal: 956 << 20)
                        : ServerHealth(processor: load, memoryUsed: Int64(used * gigabyte), memoryTotal: 16 << 30, battery: .init(level: 0.72, power: .pluggedIn)))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func accept(_ request: IncomingRequest, path: String?, password: String?) async throws {
        await update {
            $0.requests.removeAll { $0.id == request.id }
            $0.dismissedFolders.removeAll { $0.id == request.id }
        }
        switch request {
        case .device(let id, let name, let address):
            try await addServer(ServerDraft(id: id, name: name, addresses: [address]))
        case .folder(let id, let label, let server, _, let isEncrypted):
            try await addFolder(FolderDraft(id: id, label: label, path: path ?? "\(NSHomeDirectory())/\(label)", serverIDs: [server], encryptionPassword: isEncrypted ? password : nil))
        }
    }
    public func dismiss(_ request: IncomingRequest) async throws {
        await update {
            $0.requests.removeAll { $0.id == request.id }
            if request.isFolder { $0.dismissedFolders.append(request) }
        }
    }

    public func trafficHistory(days: Int) -> [TrafficDay] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return (0..<days).reversed().map { ago in
            let t = Double(ago)
            let down = max(0, 1.4e9 * (1 + sin(t / 2.7)) * (ago % 9 == 4 ? 3.1 : 1) + 1.2e8)
            return TrafficDay(day: formatter.string(from: .now.addingTimeInterval(-86_400 * t)), download: Int64(down), upload: Int64(down * (0.24 + 0.16 * sin(t))))
        }
    }
    public func prepareToQuit() {}
}

extension GitHandoffStatus {
    static func demo(_ handoff: GitHandoff, branch: String = "main", commit: String = "a49d2769", now: Date = .now) -> Self {
        let revision = Revision(branch: branch, commit: commit)
        return Self(handoff: handoff, phase: .ready,
                    message: "All local branches, staging and saved files matched. Stashes stay local.",
                    local: revision, remote: revision, checkedAt: now)
    }
}
