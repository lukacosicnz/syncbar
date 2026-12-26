import Foundation
import ServerSetup
import SyncthingKit

// Servers that sync with each other as well, so they stay up to date while this Mac is asleep.
extension SyncSession {
    public func sshTarget(for server: DeviceID) async -> SSHTarget? { memory.sshTargets[server] }

    func remember(_ target: SSHTarget, for server: DeviceID) {
        memory.sshTargets[server] = target
        separated[server] = nil
        resetStuckProbes(for: server)
        saveMemory(force: true)
        recalculate()
        publish()
    }

    public func setSSHTarget(_ target: SSHTarget?, for server: DeviceID) async throws {
        guard let target else {
            memory.sshTargets[server] = nil
            resetStuckProbes(for: server)
            saveMemory(force: true)
            recalculate()
            return publish()
        }
        try await provisioner.withDaemon(on: target, mayAsk: true) { client in
            guard try await client.status().myID == server else { throw Self.anotherSyncthing }
        }
        guard state.peers.contains(where: { $0.deviceID == server }) else { return }
        remember(target, for: server)
    }

    public func approveThisMac(on server: DeviceID) async throws {
        guard let mac = makeSnapshot().thisDevice, let peer = state.peers.first(where: { $0.deviceID == server }), let target = memory.sshTargets[server] else {
            throw ActionError("SyncBar doesn’t know how to log in to this server.")
        }
        let builder = MeshBuilder(host: .init(id: server, name: peer.name, isUntrusted: peer.untrusted), peer: .init(id: mac.id, name: mac.name, addresses: ["dynamic"], isUntrusted: false))
        let shares = (state.configuration?.folders ?? []).filter { folder in folder.devices.contains { $0.deviceID == server } }
            .map { MeshBuilder.Share(folder: $0.id, name: $0.label.isEmpty ? $0.id : $0.label) }
        try await provisioner.withDaemon(on: target, mayAsk: true) { client in
            let known = try await client.configuration().devices.first { $0.deviceID == mac.id }
            try await builder.connect(client, sharing: shares) { _ in }
            // The same as after setting up a server: folders that it doesn't have yet are accepted there, too.
            if known == nil { try await client.patchDevice(mac.id, ["autoAcceptFolders": true]) }
            // To this Mac, being paused there looks just like being unknown.
            if known?.paused == true { try await client.resume(mac.id) }
        }
        settle(for: 20)
        try await redial(server)
        publish()
    }

    public func health(of server: DeviceID) async -> AsyncThrowingStream<ServerHealth, any Error>? { memory.sshTargets[server].map(provisioner.health) }

    private static let anotherSyncthing = ActionError("The Syncthing running there is another one than the one this Mac syncs with.")

    public func folders(on server: DeviceID, mayAsk: Bool) async throws -> [ServerFolder] {
        guard let target = memory.sshTargets[server] else { return [] }
        return try await provisioner.withDaemon(on: target, mayAsk: mayAsk) { client in
            let status = try await client.status()
            guard status.myID == server else { throw Self.anotherSyncthing }
            return try await client.configuration().folders.map { folder in
                let isAtHome = folder.path.hasPrefix(status.tilde + "/")
                return ServerFolder(id: folder.id, name: folder.label.isEmpty ? folder.id : folder.label, path: isAtHome ? "~" + folder.path.dropFirst(status.tilde.count) : folder.path,
                                    isEncrypted: folder.type == Folder.Direction.receiveEncrypted.rawValue)
            }
        }
    }

    public func failedItems(on server: DeviceID) async throws -> [FailedItem] {
        guard let target = memory.sshTargets[server] else { return [] }
        let folders = (state.configuration?.folders ?? []).filter { folder in !folder.paused && folder.devices.contains { $0.deviceID == server } }.map(\.id)
        return try await provisioner.withDaemon(on: target, mayAsk: false) { client in
            guard try await client.status().myID == server else { return [] }
            var items: [FailedItem] = []
            for folder in folders {
                guard let status = try? await client.folderStatus(folder) else { continue }
                if status.state == "error" {
                    items.append(FileError(path: "", error: status.error).item(in: folder))
                } else if status.errors > 0 {
                    items += try await client.folderErrors(folder).map { $0.item(in: folder) }
                }
            }
            return items
        }
    }

    // MARK: Standstill inspection

    func updateStuck(_ detected: [Delivery: Amount], at now: Date) {
        let activeDeliveries = Set(detected.keys)
        remoteChecks = remoteChecks.filter { activeDeliveries.contains($0.key) }
        let activeServers = Set(detected.keys.map(\.server))
        for (server, task) in stuckProbes where !activeServers.contains(server) {
            task.cancel()
            stuckProbes[server] = nil
        }

        var holds: [Delivery: RemoteHold] = [:]
        var checking: Set<Delivery> = []
        var toProbe: [DeviceID: [String]] = [:]

        for delivery in detected.keys {
            let server = delivery.server
            guard memory.sshTargets[server] != nil else { continue }
            let inBackoff = stuckProbeFailedAt[server].map { now.timeIntervalSince($0) < stuckFailureBackoff } ?? false
            if let check = remoteChecks[delivery] {
                holds[delivery] = check.hold
                if !inBackoff, now.timeIntervalSince(check.at) >= stuckRecheckInterval {
                    toProbe[server, default: []].append(delivery.folder)
                }
            } else if !inBackoff {
                checking.insert(delivery)
                toProbe[server, default: []].append(delivery.folder)
            }
        }

        state.stuck = detected
        state.remoteHolds = holds
        state.checkingStuck = checking

        for (server, folders) in toProbe where stuckProbes[server] == nil {
            guard let target = memory.sshTargets[server] else { continue }
            let currentGeneration = generation
            let uniqueFolders = Array(Set(folders)).sorted()
            stuckProbes[server] = Task { [weak self] in
                await self?.probeStuck(server: server, target: target, folders: uniqueFolders, generation: currentGeneration)
            }
        }
    }

    func forgetStuck(_ delivery: Delivery) {
        standstills.forget(delivery)
        remoteChecks[delivery] = nil
        state.stuck[delivery] = nil
        state.remoteHolds[delivery] = nil
        state.checkingStuck.remove(delivery)
    }

    func resetStuckProbes() {
        for task in stuckProbes.values { task.cancel() }
        stuckProbes = [:]
        remoteChecks = [:]
        stuckProbeFailedAt = [:]
        state.stuck = [:]
        state.remoteHolds = [:]
        state.checkingStuck = []
    }

    func resetStuckProbes(for server: DeviceID) {
        stuckProbes[server]?.cancel()
        stuckProbes[server] = nil
        stuckProbeFailedAt[server] = nil
        remoteChecks = remoteChecks.filter { $0.key.server != server }
        state.remoteHolds = state.remoteHolds.filter { $0.key.server != server }
        state.checkingStuck = state.checkingStuck.filter { $0.server != server }
    }

    private func probeStuck(server: DeviceID, target: SSHTarget, folders: [String], generation: Int) async {
        let result = try? await remoteHolds(on: server, target: target, folders: folders)
        guard !Task.isCancelled else { return }
        stuckProbes[server] = nil
        guard self.generation == generation, memory.sshTargets[server] == target else { return }
        let now = Date.now
        if let result {
            stuckProbeFailedAt[server] = nil
            for folder in folders {
                let delivery = Delivery(folder: folder, server: server)
                guard state.stuck[delivery] != nil else { continue }
                remoteChecks[delivery] = (hold: result[folder] ?? .unknown, at: now)
            }
        } else {
            stuckProbeFailedAt[server] = now
        }
        recalculate()
        publish()
    }

    /// Asks a server over SSH why it hasn't taken items for these folders. Returns `nil` if the login leads to another Syncthing.
    private func remoteHolds(on server: DeviceID, target: SSHTarget, folders: [String]) async throws -> [String: RemoteHold]? {
        try await provisioner.withDaemon(on: target, mayAsk: false) { client in
            guard try await client.status().myID == server else { return nil }
            var holds: [String: RemoteHold] = [:]
            for folder in folders {
                if let status = try? await client.folderStatus(folder) {
                    holds[folder] = await Self.remoteHold(for: folder, status: status, using: client)
                } else {
                    holds[folder] = .unknown
                }
            }
            return holds
        }
    }

    static func remoteHold(for folder: String, status: FolderStatus, using client: SyncthingClient) async -> RemoteHold {
        if status.state == "error", !status.error.isEmpty {
            let item = FileError(path: "", error: status.error).item(in: folder)
            return .failed(reasons: [item.reason], causes: item.cause.map { [$0] } ?? [])
        }
        if status.errors > 0, let errors = try? await client.folderErrors(folder) {
            let actionable = errors.filter { !$0.isInterruption && !$0.isUnavailable }
            if !actionable.isEmpty {
                let items = actionable.map { $0.item(in: folder) }
                var seen = Set<String>()
                let reasons = items.map(\.reason).filter { seen.insert($0).inserted }
                let present = Set(items.compactMap(\.cause))
                let causes = FailedItem.Cause.allCases.filter { present.contains($0) }
                return .failed(reasons: reasons, causes: causes)
            }
        }
        return switch status.state {
        case "scanning", "scan-waiting": .busy(.scanning)
        case "cleaning", "clean-waiting": .busy(.cleaning)
        case "starting", "sync-preparing", "sync-waiting", "syncing": .busy(.preparing)
        default: .unknown
        }
    }

    private struct Pair: Sendable {
        var first: DeviceConfiguration
        var second: DeviceConfiguration
        var shares: [MeshBuilder.Share]

        func builder(on host: DeviceID) -> MeshBuilder {
            let (host, peer) = host == first.deviceID ? (first, second) : (second, first)
            return MeshBuilder(host: .init(id: host.deviceID, name: host.name, isUntrusted: host.untrusted),
                               peer: .init(id: peer.deviceID, name: peer.name, addresses: peer.addresses, isUntrusted: peer.untrusted))
        }
    }

    private func pairs() -> [Pair] {
        let peers = state.peers
        return peers.enumerated().flatMap { index, first in
            peers.dropFirst(index + 1).compactMap { second in
                let shares = (state.configuration?.folders ?? []).filter { folder in
                    folder.devices.contains { $0.deviceID == first.deviceID } && folder.devices.contains { $0.deviceID == second.deviceID }
                }.map { folder in
                    // The one of these two. Somebody may have given another server a password of its own.
                    let encrypted = folder.devices.first { [first.deviceID, second.deviceID].contains($0.deviceID) && !$0.encryptionPassword.isEmpty }
                    return MeshBuilder.Share(folder: folder.id, name: folder.label.isEmpty ? folder.id : folder.label, password: encrypted?.encryptionPassword)
                }
                return shares.isEmpty ? nil : Pair(first: first, second: second, shares: shares)
            }
        }
    }

    /// What one server says about the others.
    private struct Report: Sendable {
        var configuration: Configuration
        var connected: Set<DeviceID> = []
        /// Servers that hang up on it, because they don't know it.
        var refusing: Set<DeviceID> = []
        /// Folders that it offers them in vain.
        var declined: [DeviceID: Set<String>] = [:]

        init?(_ client: SyncthingClient, id: DeviceID, peers: [DeviceID: [String]]) async throws {
            let status = try await client.status()
            guard status.myID == id else { return nil }
            configuration = try await client.configuration()
            let connections = try await client.connections().connections, statistics = try await client.deviceStatistics(), discovered = try await client.discovery()
            // Its clock may be different from this Mac's.
            let now = status.startTime.map { $0 + Double(status.uptime) } ?? .now
            for (peer, folders) in peers {
                guard let device = configuration.devices.first(where: { $0.deviceID == peer }) else { continue }
                if connections[peer.rawValue]?.connected == true {
                    connected.insert(peer)
                    for folder in folders where try await client.completion(folder: folder, device: peer).remoteState == "notSharing" { declined[peer, default: []].insert(folder) }
                } else {
                    let reason = OfflineReason(addresses: device.addresses, discovered: discovered[peer.rawValue]?.addresses ?? [], dials: status.lastDialStatus,
                                               statistics: statistics[peer.rawValue], isMacOffline: false, now: now)
                    if reason == .notAccepted { refusing.insert(peer) }
                }
            }
        }
    }

    public func serverLinks() async -> [ServerLink] {
        let pairs = pairs()
        let involved = Set(pairs.flatMap { [$0.first.deviceID, $0.second.deviceID] })
        let targets = memory.sshTargets.filter { involved.contains($0.key) }
        let reports = await withTaskGroup(of: (DeviceID, Report?).self) { group in
            for (id, target) in targets {
                var peers: [DeviceID: [String]] = [:]
                for pair in pairs {
                    if pair.first.deviceID == id { peers[pair.second.deviceID] = pair.shares.map(\.folder) }
                    if pair.second.deviceID == id { peers[pair.first.deviceID] = pair.shares.map(\.folder) }
                }
                group.addTask { [provisioner, peers] in
                    let report = try? await provisioner.withDaemon(on: target, mayAsk: false) { try await Report($0, id: id, peers: peers) }
                    return (id, report ?? nil)
                }
            }
            var reports: [DeviceID: Report] = [:]
            for await (id, report) in group { reports[id] = report }
            return reports
        }
        return pairs.map { ServerLink($0.first.deviceID, $0.second.deviceID, state: state(of: $0, reports)) }
    }

    private func state(of pair: Pair, _ reports: [DeviceID: Report]) -> ServerLink.State {
        let views = [(pair.first.deviceID, pair.second.deviceID), (pair.second.deviceID, pair.first.deviceID)].compactMap { host, peer in reports[host].map { (host: host, peer: peer, report: $0) } }
        if views.isEmpty { return .unknown }
        // What can be done from here comes first.
        let missing = views.flatMap { pair.builder(on: $0.host).missing(in: $0.report.configuration, pair.shares).map(\.folder) }
        func names(_ folders: some Collection<String>) -> [String] { pair.shares.filter { folders.contains($0.folder) }.map(\.name) }
        if !missing.isEmpty { return .incomplete(folders: names(missing)) }
        if !views.contains(where: { $0.report.connected.contains($0.peer) }) {
            return views.first { $0.report.refusing.contains($0.peer) }.map { .notApproved(by: $0.peer) } ?? .disconnected
        }
        for view in views { if let declined = view.report.declined[view.peer] { return .notShared(by: view.peer, folders: names(declined)) } }
        return .connected
    }

    public func connectServers(_ link: ServerLink, targets: [DeviceID: SSHTarget]) async throws {
        guard let pair = pairs().first(where: { Set([$0.first.deviceID, $0.second.deviceID]) == Set([link.first, link.second]) }) else {
            throw ActionError("These servers don’t have a folder in common anymore.")
        }
        // See `connectServersQuietly`.
        await separating?.value
        try await connect(pair, targets: targets, mayAsk: true)
        for (server, target) in targets { remember(target, for: server) }
    }

    private func connect(_ pair: Pair, targets: [DeviceID: SSHTarget], mayAsk: Bool) async throws {
        // The trusted server first: it is the one that has to know the password.
        let hosts = [pair.first, pair.second].sorted { !$0.untrusted && $1.untrusted }
        var reached = false, failure: (any Error)?
        for host in hosts {
            guard let target = targets[host.deviceID] ?? memory.sshTargets[host.deviceID] else { continue }
            let builder = pair.builder(on: host.deviceID), shares = pair.shares
            do {
                try await provisioner.withDaemon(on: target, mayAsk: mayAsk) { client in
                    try await builder.connect(client, sharing: shares) { await self.note(DirectShare(folder: $0.folder, on: builder.host.id, with: builder.peer.id)) }
                }
                reached = true
            } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
        if !reached { throw ActionError("Enter how to log in to at least one of the servers.") }
    }

    private func note(_ share: DirectShare) {
        memory.directShares.insert(share)
        saveMemory(force: true)
    }

    /// After a change to who shares what: connects servers that can be reached without asking. A folder that was
    /// just shared needs a moment to appear on the server, hence several attempts.
    func connectServersQuietly() {
        guard !memory.sshTargets.isEmpty, state.peers.count > 1 else { return }
        meshing?.cancel()
        meshing = Task { [weak self] in
            // A server may just be told to stop sharing what is shared again now. That has to come first.
            await self?.separating?.value
            for delay in [4.0, 10, 30, 90] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, await self.connectReachableServers() == false else { return }
            }
        }
    }

    /// - Returns: whether nothing is left to do.
    private func connectReachableServers() async -> Bool {
        let links = await serverLinks()
        var isDone = true
        for pair in pairs() {
            guard let link = links.first(where: { Set([$0.first, $0.second]) == Set([pair.first.deviceID, pair.second.deviceID]) }), case .incomplete = link.state else { continue }
            try? await connect(pair, targets: [:], mayAsk: false)
            isDone = false
        }
        return isDone
    }

    // MARK: Taking it back

    /// Before a server is removed: makes the others stop syncing with it.
    /// - Returns: the names of those that couldn't be reached and may go on with it.
    func disconnectOthers(from id: DeviceID) async -> [String] {
        // An attempt that is still under way would put back what is taken away here.
        meshing?.cancel()
        await meshing?.value
        // What `connect` has done isn't all there is. A server may have accepted a folder by itself.
        var folders = Dictionary(grouping: memory.directShares.filter { $0.with == id }, by: \.on).mapValues { Set($0.map(\.folder)) }
        for pair in pairs() where [pair.first.deviceID, pair.second.deviceID].contains(id) {
            let other = pair.first.deviceID == id ? pair.second.deviceID : pair.first.deviceID
            if memory.sshTargets[other] != nil { folders[other, default: []].formUnion(pair.shares.map(\.folder)) }
        }
        return await withTaskGroup(of: String?.self) { group in
            for (server, folders) in folders {
                guard let name = state.peers.first(where: { $0.deviceID == server })?.name else { continue }
                group.addTask {
                    // The removed one goes on offering them.
                    do { try await self.disconnect(server, from: id, folders: folders, forGood: true) } catch { return name }
                    return nil
                }
            }
            var unreachable: [String] = []
            for await name in group { if let name { unreachable.append(name) } }
            return unreachable.sorted()
        }
    }

    /// After servers have left a folder: they and the others stop syncing it with each other. Syncthing does that by
    /// itself where this Mac has introduced them, but not for what `connect` has done, or a server on its own.
    /// - Returns: what the user has to know if that wasn't possible.
    func separate(_ leaving: Set<DeviceID>, from staying: Set<DeviceID>, in folder: String) async -> PartialSuccess? {
        meshing?.cancel()
        await meshing?.value
        let made = memory.directShares.filter { $0.folder == folder && !(staying.contains($0.on) && staying.contains($0.with)) }
        let possible = staying.flatMap { one in leaving.flatMap { [DirectShare(folder: folder, on: $0, with: one), DirectShare(folder: folder, on: one, with: $0)] } }.filter { memory.sshTargets[$0.on] != nil }
        memory.unwantedShares.formUnion(possible)
        saveMemory(force: true)
        // The one that leaves goes first, so that it doesn't offer the folder again. Asking a server that is away would only take long.
        for share in made.union(possible.filter { state.isConnected($0.on) }).sorted(by: { leaving.contains($0.on) && !leaving.contains($1.on) }) {
            try? await disconnect(share.on, from: share.with, folders: [folder], forGood: staying.contains(share.on) && isOffered(share))
        }
        // One side is enough to end it, but the one that leaves may belong to somebody else, who can change that again.
        let rest = made.filter { memory.unwantedShares.contains($0) && !(leaving.contains($0.on) && !isOffered($0)) }
        if rest.isEmpty { return nil }
        func names(_ ids: [DeviceID]) -> [String] { state.peers.filter { ids.contains($0.deviceID) }.map(\.name) }
        let hosts = names(rest.map(\.on)), peers = names(rest.map(\.with)).formatted()
        return PartialSuccess(title: "This Mac doesn’t share the folder with \(peers) anymore",
                              message: "But \(hosts.formatted()) still \(hosts.count == 1 ? "does" : "do"), because SyncBar couldn’t log in there. It tries again the next time \(hosts.formatted()) \(hosts.count == 1 ? "connects" : "connect"). You can also remove \(peers) from the folder in Syncthing on \(hosts.formatted()).")
    }

    /// Whether the other server goes on offering a folder, as far as is known.
    private func isOffered(_ share: DirectShare) -> Bool { memory.sshTargets[share.with] == nil || memory.unwantedShares.contains(share.reversed) || !state.peers.contains { $0.deviceID == share.with } }

    /// Makes a server stop syncing folders with another one.
    private func disconnect(_ server: DeviceID, from id: DeviceID, folders: Set<String>, forGood: Bool) async throws {
        let shares = folders.map { DirectShare(folder: $0, on: server, with: id) }
        // Noted first. If it doesn't work now, `finishSeparating` tries it again.
        memory.unwantedShares.formUnion(shares)
        saveMemory(force: true)
        guard let host = state.peers.first(where: { $0.deviceID == server }), let target = memory.sshTargets[server] else { throw SyncthingError.notRunning }
        let builder = MeshBuilder(host: .init(id: server, name: host.name, isUntrusted: host.untrusted), peer: .init(id: id, name: "", addresses: [], isUntrusted: false))
        try await provisioner.withDaemon(on: target, mayAsk: false) { try await builder.disconnect($0, folders: folders, forGood: forGood) }
        memory.unwantedShares.subtract(shares)
        memory.directShares.subtract(shares)
        saveMemory(force: true)
    }

    /// Tells servers that were away what they have to stop sharing, once they are back.
    func finishSeparating() {
        guard !memory.unwantedShares.isEmpty, separating == nil, let configuration = state.configuration else { return }
        let peers = Set(state.peers.map(\.deviceID))
        memory.unwantedShares = memory.unwantedShares.filter { share in
            let members = configuration.folders.first { $0.id == share.folder }?.devices.map(\.deviceID) ?? []
            // The user may have changed their mind.
            return peers.contains(share.on) && !(members.contains(share.on) && members.contains(share.with))
        }
        let ready = memory.unwantedShares.filter { share in
            guard state.isConnected(share.on), memory.sshTargets[share.on] != nil else { return false }
            // Some servers lock out whoever fails to log in too often.
            guard let last = separated[share.on] else { return true }
            return last.at < .now - (last.connection != state.connections[share.on.rawValue]?.startedAt ? 600 : 3600)
        }
        if ready.isEmpty { return }
        for server in Set(ready.map(\.on)) { separated[server] = (.now, state.connections[server.rawValue]?.startedAt) }
        separating = Task {
            for (link, shares) in Dictionary(grouping: ready, by: { [$0.on, $0.with] }) where !Task.isCancelled {
                try? await disconnect(link[0], from: link[1], folders: Set(shares.map(\.folder)), forGood: shares.contains(where: isOffered))
            }
            separating = nil
        }
    }
}
