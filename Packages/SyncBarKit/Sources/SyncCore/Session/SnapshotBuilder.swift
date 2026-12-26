import Foundation
import SyncthingKit

/// Everything about the moment that doesn't come from the daemon.
struct SnapshotContext: Sendable {
    struct Size: Sendable, Equatable, Codable {
        var bytes: Int64
        var files: Int
    }

    var now: Date
    var engine: EngineInfo
    var isMacOffline = false
    /// Until then a missing connection is "connecting" rather than "offline".
    var settlesAt = Date.distantPast
    var pause: PauseState?
    var rates = RateMeter()
    var deviceRates: [String: (download: Double, upload: Double)] = [:]
    /// Estimated bytes each connected server still needs.
    var uploadRemaining: [DeviceID: Int64] = [:]
    var job = JobTracker.Report()
    /// A paused folder reports a size of zero, so the last known one is shown instead.
    var rememberedSizes: [String: Size] = [:]
    var trafficToday = TrafficDay(day: "", download: 0, upload: 0)
    var isSlowModeActive = false
    /// Shown for servers that this app is pausing or connecting again right now, instead of every step in between.
    var heldLinks: [DeviceID: Server.Link] = [:]
    var dismissedRequests: Set<String> = []
    /// Servers that SyncBar can log in to.
    var logins: Set<DeviceID> = []
    /// How long a server may take to confirm a folder before that needs somebody's attention.
    var answerTime: TimeInterval = 15
}

/// How much is left in each direction, before any estimation.
struct Workload: Sendable, Equatable {
    var download: Int64 = 0
    /// Bytes per connected server that accepts the folder.
    var upload: [DeviceID: Int64] = [:]
    var items = 0
    /// Servers that have to send or take something for it.
    var partners: Set<DeviceID> = []
}

extension DaemonState {
    func isConnected(_ id: DeviceID) -> Bool { connections[id.rawValue]?.connected ?? false }

    /// What a server still has to get from this Mac.
    private func missing(_ folder: FolderConfiguration, on device: DeviceID) -> Amount {
        guard let remote = completion[folder.id]?[device] else { return Amount() }
        guard folder.devices.count > 2, let own = folders[folder.id], own.need.items > 0 else { return remote.need }
        // Until the lists have been compared: a new file on one server is usually missing everywhere else.
        return remote.need - (overlaps[Delivery(folder: folder.id, server: device)] ?? own.need)
    }

    /// The part of it that is on its way.
    private func outgoing(_ folder: FolderConfiguration, to device: DeviceID) -> Amount {
        missing(folder, on: device) - (stuck[Delivery(folder: folder.id, server: device)] ?? Amount())
    }

    /// What this Mac still has to get, except for what it can't get.
    private func incoming(_ folder: FolderConfiguration) -> Amount {
        guard let status = folders[folder.id], folder.type != Folder.Direction.sendOnly.rawValue else { return Amount() }
        return status.need - (leftovers[folder.id] ?? Amount())
    }

    /// Folders for which Syncthing couldn't say what a connected server has.
    var unknownFolders: [String] {
        movingFolders.filter { folder, online in online.contains { completion[folder.id]?[$0] == nil } }.map(\.folder.id)
    }

    var movingFolders: [(folder: FolderConfiguration, online: [DeviceID])] {
        (configuration?.folders ?? []).filter { !$0.paused && folders[$0.id]?.state != "error" }.map { folder in
            (folder, folder.devices.map(\.deviceID).filter { $0 != myID && isConnected($0) })
        }
    }

    /// What servers need that are there and accept the folder.
    func deliveries() -> [Delivery: Amount] {
        var result: [Delivery: Amount] = [:]
        for (folder, online) in movingFolders {
            for device in online where completion[folder.id]?[device]?.remoteState == "valid" { result[Delivery(folder: folder.id, server: device)] = missing(folder, on: device) }
        }
        return result
    }

    /// Work that can make progress right now. A folder nobody online shares, one the server hasn't accepted, one that
    /// has stopped with an error or single items that can't be written aren't counted: they would show up as a
    /// transfer that never moves.
    func workload() -> Workload {
        var work = Workload()
        for (folder, online) in movingFolders where !online.isEmpty {
            let incoming = incoming(folder)
            work.download += incoming.bytes
            work.items += incoming.items
            if incoming.items > 0 {
                // A server that needs just as much is waiting for the same files.
                let sources = online.filter { (completion[folder.id]?[$0]?.need.items ?? 0) < incoming.items }
                work.partners.formUnion(sources.isEmpty ? online : sources)
            }
            for device in online where completion[folder.id]?[device]?.remoteState == "valid" {
                let outgoing = outgoing(folder, to: device)
                guard outgoing.items > 0 || outgoing.bytes > 0 else { continue }
                work.upload[device, default: 0] += outgoing.bytes
                work.items += outgoing.items
                work.partners.insert(device)
            }
        }
        return work
    }

    func makeSnapshot(_ context: SnapshotContext) -> SyncSnapshot {
        var snapshot = SyncSnapshot()
        snapshot.engine = context.engine
        snapshot.engine.version = version ?? context.engine.version
        snapshot.engine.startedAt = status?.startTime
        snapshot.engine.memory = status.map(\.sys)
        snapshot.isMacOffline = context.isMacOffline
        snapshot.pause = context.pause
        snapshot.trafficToday = context.trafficToday
        snapshot.isSlowModeActive = context.isSlowModeActive
        snapshot.activity = activity

        guard let configuration, let myID else {
            snapshot.status = snapshot.resolvedStatus()
            return snapshot
        }

        snapshot.thisDevice = ThisDevice(id: myID, name: configuration.devices.first { $0.deviceID == myID }?.name ?? "")
        snapshot.options = EngineOptions(configuration.options)
        let reported = workload().upload
        snapshot.servers = peers.map { server($0, context, reported) }
        snapshot.folders = configuration.folders.filter { !adding.contains($0.id) }.map { folder($0, context, reported) }
        snapshot.transfer = transfer(context)
        let requests = requests()
        snapshot.requests = requests.filter { !context.dismissedRequests.contains($0.id) }
        snapshot.dismissedFolders = requests.filter { context.dismissedRequests.contains($0.id) && $0.isFolder }
        snapshot.problems = problems(snapshot, context)
        snapshot.status = snapshot.resolvedStatus()
        return snapshot
    }

    // MARK: Servers

    private func server(_ device: DeviceConfiguration, _ context: SnapshotContext, _ reported: [DeviceID: Int64]) -> Server {
        let connection = connections[device.deviceID.rawValue]
        let statistics = deviceStatistics[device.deviceID.rawValue]
        // Of a folder that is paused, only what was missing before is known. It won't be sent when the server is back.
        let paused = Set((configuration?.folders ?? []).filter(\.paused).map(\.id))
        let shared = completion.filter { !paused.contains($0.key) }.values.compactMap { $0[device.deviceID] }
        let total = shared.reduce(Int64(0)) { $0 + $1.globalBytes }
        var need = shared.reduce(Int64(0)) { $0 + $1.needBytes }
        if let estimate = context.uploadRemaining[device.deviceID] { need = max(0, need - (reported[device.deviceID] ?? 0)) + estimate }
        let rates = context.deviceRates[device.deviceID.rawValue] ?? (0, 0)

        let link: Server.Link = if let held = context.heldLinks[device.deviceID] {
            held
        } else if device.paused {
            .paused
        } else if let connection, connection.connected {
            .connected(Server.Connection(connection))
        } else if context.now < context.settlesAt {
            .connecting
        } else {
            .offline(OfflineReason(addresses: device.addresses, discovered: discovered[device.deviceID.rawValue]?.addresses ?? [], dials: status?.lastDialStatus ?? [:],
                                   statistics: statistics, disconnect: disconnectReasons[device.deviceID], wasWelcomed: welcomed.contains(device.deviceID), isMacOffline: context.isMacOffline, now: context.now))
        }

        return Server(
            id: device.deviceID, name: device.name.isEmpty ? device.deviceID.short : device.name, link: link, addresses: device.addresses,
            clientVersion: connection.flatMap { $0.clientVersion.isEmpty ? nil : $0.clientVersion },
            lastSeen: connection?.connected == true ? nil : statistics?.lastSeen,
            pendingBytes: need, pendingItems: shared.reduce(0) { $0 + $1.need.items },
            completion: total > 0 ? min(1, max(0, 1 - Double(need) / Double(total))) : 1,
            downloadRate: rates.download, uploadRate: rates.upload,
            limits: SpeedLimits(download: device.maxRecvKbps, upload: device.maxSendKbps),
            acceptsFoldersAutomatically: device.autoAcceptFolders, isIntroducer: device.introducer, compression: device.compression, isUntrusted: device.untrusted,
            hasLogin: context.logins.contains(device.deviceID))
    }

    // MARK: Folders

    private func folder(_ configured: FolderConfiguration, _ context: SnapshotContext, _ reported: [DeviceID: Int64]) -> Folder {
        let status = folders[configured.id]
        let statistics = folderStatistics[configured.id]
        let peers = configured.devices.map(\.deviceID).filter { $0 != myID }
        let online = peers.filter(isConnected)
        let path = expand(configured.path)
        let direction = Folder.Direction(rawValue: configured.type) ?? .both

        // Several servers may need the same files; the folder is done when the slowest one is. One that isn't there says
        // so itself, as long as another one is.
        var sending = Amount()
        for peer in online.isEmpty ? peers : online {
            guard let remote = completion[configured.id]?[peer], remote.remoteState != "notSharing", remote.remoteState != "paused" else { continue }
            var amount = outgoing(configured, to: peer)
            // Hand the estimate for the server down to its folders in proportion.
            if remote.remoteState == "valid", let total = reported[peer], total > 0, let estimate = context.uploadRemaining[peer] {
                amount.bytes = Int64(Double(amount.bytes) * Double(estimate) / Double(total))
            }
            sending = Amount(items: max(sending.items, amount.items), bytes: max(sending.bytes, amount.bytes))
        }

        // Files that only a server has that isn't there don't count as failed, they're what is left to do.
        let waiting = fileErrors[configured.id]?.count { isWaiting($0, in: configured.id) } ?? 0
        var needed = incoming(configured)
        if waiting > 0, let left = leftovers[configured.id] { needed = waiting >= left.items ? left : Amount(items: needed.items + waiting, bytes: needed.bytes) }
        let isWaitingForServer = waiting > 0 && online.count < peers.count

        let remembered = context.rememberedSizes[configured.id]
        var folder = Folder(
            id: configured.id, label: configured.label, path: path, direction: direction, isPaused: configured.paused,
            totalBytes: configured.paused ? remembered?.bytes ?? 0 : status?.globalBytes ?? remembered?.bytes ?? 0,
            totalFiles: configured.paused ? remembered?.files ?? 0 : status?.globalFiles ?? remembered?.files ?? 0,
            neededBytes: needed.bytes, neededItems: needed.items - needed.deletions, neededDeletes: needed.deletions,
            outgoingBytes: sending.bytes, outgoingItems: sending.items, failedItems: max(0, (status?.errors ?? 0) - waiting),
            unexpectedLocalChanges: direction == .receiveOnly || direction == .receiveEncrypted ? status?.receiveOnlyTotalItems ?? 0 : 0,
            lastScan: statistics?.lastScan,
            lastChange: statistics?.lastFile.flatMap { file in file.at.map { Folder.LastChange(name: file.filename, at: $0, wasDeleted: file.deleted) } },
            sharedWith: peers, encryptedFor: Set(configured.devices.filter { !$0.encryptionPassword.isEmpty }.map(\.deviceID)), configuration: FolderSettings(configured))

        folder.awaiting = Set(online.filter { peer in
            // Without any word from Syncthing about it, nobody can say that it's up to date.
            completion[configured.id]?[peer] == nil || isTakingItsTime(peer, with: configured.id, context)
                || checkingStuck.contains(Delivery(folder: configured.id, server: peer))
        })

        folder.state = if configured.paused {
            .paused
        } else if let status, status.state.hasPrefix("sync"), leftovers[configured.id] == status.need {
            // Every few minutes Syncthing has another go at what it couldn't write. That isn't worth mentioning.
            isWaitingForServer ? .outOfDate : .upToDate
        } else if let status {
            switch status.state {
            case "idle":
                // A new folder is idle for a moment before Syncthing looks at its files for the first time.
                if let statistics, statistics.lastScan == nil {
                    .scanning(progress: nil)
                } else {
                    needed.items == 0 ? .upToDate : online.isEmpty || isWaitingForServer ? .outOfDate : .waiting
                }
            case "scanning": .scanning(progress: scanProgress[configured.id])
            case "starting", "scan-waiting", "sync-waiting", "clean-waiting": .waiting
            case "sync-preparing": .preparing
            case "syncing": .syncing
            case "cleaning": .cleaning
            case "error": .failed(FolderFailure(message: status.error, path: path))
            default: .unknown
            }
        } else {
            .unknown
        }
        return folder
    }

    /// Whether a server may still be about to say that it takes part in a folder.
    private func isTakingItsTime(_ server: DeviceID, with folder: String, _ context: SnapshotContext) -> Bool {
        unanswered[Delivery(folder: folder, server: server)].map { context.now.timeIntervalSince($0) < context.answerTime } ?? false
    }

    private func expand(_ path: String) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return path }
        return (status?.tilde ?? NSHomeDirectory()) + path.dropFirst()
    }

    // MARK: Transfer

    private func transfer(_ context: SnapshotContext) -> TransferSummary {
        let work = workload()
        var transfer = TransferSummary()
        transfer.downloadRate = context.rates.download
        transfer.uploadRate = context.rates.upload
        transfer.history = context.rates.history
        transfer.downloadRemaining = work.download
        transfer.uploadRemaining = work.upload.reduce(0) { $0 + (context.uploadRemaining[$1.key] ?? $1.value) }
        transfer.itemsRemaining = work.items
        transfer.progress = context.job.progress
        transfer.timeRemaining = context.job.timeRemaining
        transfer.isStalled = context.job.isStalled
        transfer.isWaiting = context.job.isWaiting
        // A folder that is paused in the middle of a file doesn't say that it has stopped.
        let working = Set(configuration?.folders.filter { !$0.paused && folders[$0.id]?.state == "syncing" }.map(\.id) ?? [])
        transfer.activeFiles = downloads.filter { working.contains($0.key) }.flatMap { folder, files in
            files.map { FileTransfer(folderID: folder, path: $0.key, bytesDone: $0.value.bytesDone, bytesTotal: $0.value.bytesTotal) }
        }.sorted { ($0.bytesTotal, $0.path) > ($1.bytesTotal, $1.path) }
        return transfer
    }

    // MARK: Requests and problems

    private func requests() -> [IncomingRequest] {
        let known = Set(configuration?.devices.map(\.deviceID.rawValue) ?? [])
        let devices = pendingDevices.filter { !known.contains($0.key) }.map { IncomingRequest.device(DeviceID(trusted: $0.key), name: $0.value.name, address: $0.value.address) }
        let folders = pendingFolders.flatMap { id, folder in
            folder.offeredBy.compactMap { device, offer -> IncomingRequest? in
                guard let server = configuration?.devices.first(where: { $0.deviceID.rawValue == device }) else { return nil }
                return .folder(id: id, label: offer.label, from: server.deviceID, serverName: server.name.isEmpty ? server.deviceID.short : server.name, isEncrypted: offer.remoteEncrypted)
            }
        }
        return (folders + devices).sorted { $0.id < $1.id }
    }

    private func problems(_ snapshot: SyncSnapshot, _ context: SnapshotContext) -> [Problem] {
        var problems: [Problem] = []

        for folder in snapshot.folders where !folder.isPaused {
            if case .failed(let failure) = folder.state {
                problems.append(.folderFailed(id: folder.id, name: folder.name, path: folder.path, failure))
                continue
            }
            if folder.failedItems > 0 {
                let errors = (fileErrors[folder.id] ?? []).filter { !isWaiting($0, in: folder.id) }
                let reasons = Set(errors.map(\.humanReason))
                // Privacy blocks hit whole folders at once, and there is a specific fix for them.
                if !errors.isEmpty, errors.allSatisfy({ $0.error.localizedCaseInsensitiveContains("operation not permitted") }) {
                    problems.append(.folderFailed(id: folder.id, name: folder.name, path: folder.path, .blockedByMacOS))
                } else {
                    problems.append(.filesFailed(folderID: folder.id, name: folder.name, count: folder.failedItems, sample: reasons.count == 1 ? reasons.first : nil))
                }
            }
            if folder.unexpectedLocalChanges > 0 {
                problems.append(.unexpectedLocalChanges(folderID: folder.id, name: folder.name, count: folder.unexpectedLocalChanges))
            }
            if folder.direction == .sendOnly, let status = folders[folder.id], status.needItems + status.needDeletes > 0 {
                problems.append(.unexpectedServerChanges(folderID: folder.id, name: folder.name, count: status.needItems + status.needDeletes))
            }
            if folder.sharedWith.isEmpty { problems.append(.folderNotShared(id: folder.id, name: folder.name)) }
            for server in snapshot.servers where server.isConnected && folder.sharedWith.contains(server.id) {
                switch completion[folder.id]?[server.id]?.remoteState {
                case "unknown", "notSharing":
                    if !folder.awaiting.contains(server.id) { problems.append(.folderNotAccepted(folderID: folder.id, name: folder.name, serverID: server.id, serverName: server.name)) }
                case "paused":
                    let missing = completion[folder.id]?[server.id]?.need.items ?? 0
                    problems.append(.folderPausedOnServer(folderID: folder.id, name: folder.name, serverID: server.id, serverName: server.name, missing: missing))
                default: break
                }
                let isEncrypted = folder.encryptedFor.contains(server.id)
                let delivery = Delivery(folder: folder.id, server: server.id)
                if let stuck = stuck[delivery], !checkingStuck.contains(delivery) {
                    // Something deleted that stays there encrypted does no harm.
                    let count = isEncrypted ? stuck.items - stuck.deletions : stuck.items
                    if count > 0 {
                        problems.append(.itemsNotTaken(folderID: folder.id, name: folder.name, serverID: server.id, serverName: server.name, count: count, isEncrypted: isEncrypted, hold: remoteHolds[delivery] ?? .unknown))
                    }
                }
            }
        }

        for server in snapshot.servers {
            switch server.link {
            case .offline(let reason) where reason != .macOffline:
                problems.append(.serverUnreachable(server.id, name: server.name, reason, lastSeen: server.lastSeen))
            case .connected(let connection) where connection.transport == .relay && context.now.timeIntervalSince(connection.since ?? context.now) > 60:
                problems.append(.serverUsesRelay(server.id, name: server.name))
            default: break
            }
        }
        if snapshot.transfer.isStalled {
            let partners = workload().partners
            problems.append(.transferStalled(serverName: partners.count == 1 ? partners.first.flatMap { snapshot.server($0)?.name } : nil))
        }
        if needsRestart { problems.append(.restartNeeded) }
        // Stable within one severity, so the list doesn't shuffle while someone reads it.
        return problems.enumerated().sorted { ($1.element.severity, $0.offset) < ($0.element.severity, $1.offset) }.map(\.element)
    }
}

// MARK: - Conversions from the wire

extension FolderStatus {
    var need: Amount { Amount(items: needItems + needDeletes, deletions: needDeletes, bytes: needBytes) }
}

extension Completion {
    var need: Amount { Amount(items: needItems + needDeletes, deletions: needDeletes, bytes: needBytes) }
}

extension Server.Connection {
    init(_ info: ConnectionInfo) {
        let transport: Transport = info.type.hasPrefix("relay") ? .relay : info.type.hasPrefix("quic") ? .quic : .tcp
        self.init(transport: transport, isLocal: info.isLocal, address: info.address, since: info.startedAt)
    }
}

extension EngineOptions {
    init(_ options: Configuration.Options) {
        self.init()
        globalDiscovery = options.globalAnnounceEnabled
        localDiscovery = options.localAnnounceEnabled
        relays = options.relaysEnabled
        natTraversal = options.natEnabled
        listenAddresses = options.listenAddresses
        automaticUpdates = options.autoUpgradeIntervalH > 0
        usageReporting = options.urAccepted > 0
        crashReporting = options.crashReportingEnabled
        limits = SpeedLimits(download: options.maxRecvKbps, upload: options.maxSendKbps, includeLocalNetwork: options.limitBandwidthInLan)
    }
}

extension FolderSettings {
    init(_ folder: FolderConfiguration) {
        self.init()
        watchesForChanges = folder.fsWatcherEnabled
        rescanInterval = folder.rescanIntervalS
        ignoresPermissions = folder.ignorePerms
        order = PullOrder(rawValue: folder.order) ?? .random
        minimumFreeDiskPercent = folder.minDiskFree.unit == "%" ? folder.minDiskFree.value : nil
        let params = folder.versioning.params
        versioning = switch folder.versioning.type {
        case "", "none": .off
        case "trashcan": .trash(days: Int(params["cleanoutDays"] ?? "") ?? 0)
        case "simple": .simple(copies: Int(params["keep"] ?? "") ?? 5)
        case "staggered": .staggered(maxDays: (Int(params["maxAge"] ?? "") ?? 0) / 86_400)
        default: .custom(folder.versioning.type)
        }
    }

    /// The keys to PATCH, limited to what differs from `old` so that values this app can't represent (a
    /// free-space limit in gigabytes, say) survive edits to something else.
    func patch(from old: FolderSettings?) -> [String: JSONValue] {
        var patch: [String: JSONValue] = [:]
        if watchesForChanges != old?.watchesForChanges { patch["fsWatcherEnabled"] = .bool(watchesForChanges) }
        if rescanInterval != old?.rescanInterval { patch["rescanIntervalS"] = .int(Int64(rescanInterval)) }
        if ignoresPermissions != old?.ignoresPermissions { patch["ignorePerms"] = .bool(ignoresPermissions) }
        if order != old?.order { patch["order"] = .string(order.rawValue) }
        if let percent = minimumFreeDiskPercent, percent != old?.minimumFreeDiskPercent { patch["minDiskFree"] = ["value": .double(percent), "unit": "%"] }
        guard versioning != old?.versioning else { return patch }
        // Syncthing merges `params`, so values belonging to another kind of versioning are reset explicitly.
        switch versioning {
        case .off: patch["versioning"] = ["type": ""]
        case .trash(let days): patch["versioning"] = ["type": "trashcan", "params": ["cleanoutDays": .string(String(days))]]
        case .simple(let copies): patch["versioning"] = ["type": "simple", "params": ["keep": .string(String(copies)), "cleanoutDays": "0"]]
        case .staggered(let days): patch["versioning"] = ["type": "staggered", "params": ["maxAge": .string(String(days * 86_400))]]
        case .custom: break
        }
        return patch
    }
}
