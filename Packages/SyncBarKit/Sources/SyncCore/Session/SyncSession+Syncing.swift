import Foundation
import ServerSetup
import SyncthingKit

// Pausing, folders, servers and requests.
extension SyncSession {
    func connected() throws(SyncthingError) -> SyncthingClient {
        guard let client, phase == .running else { throw .notRunning }
        return client
    }

    private func member(_ id: String) throws -> FolderConfiguration {
        guard let folder = state.configuration?.folders.first(where: { $0.id == id }) else { throw ActionError("That folder isn’t being synced anymore.") }
        return folder
    }

    // MARK: Pause and resume

    public func pause(until date: Date?) async throws { try await pauseServers(.user, until: date) }

    public func resume() async throws {
        _ = try connected()
        noteUserResumed()
        try await resumeServers(orAll: true)
        settle(for: 15)
        publish()
    }

    /// Pauses every server, one by one. Syncthing's own "pause all" would also mark this Mac's entry as
    /// paused and forget which servers had been paused individually before.
    func pauseServers(_ reason: PauseRecord.Reason, until: Date?) async throws {
        invalidateGitChecks()
        pauseChanges += 1
        defer { pauseChanges -= 1 }
        try await inTurn { try await pauseActiveServers(reason, until: until) }
    }

    private func pauseActiveServers(_ reason: PauseRecord.Reason, until: Date?) async throws {
        let client = try connected()
        guard !state.peers.isEmpty else { return }
        let active = state.peers.filter { !$0.paused || redialing.contains($0.deviceID) }.map(\.deviceID)
        let devices = (memory.pause?.devices ?? []) + active
        // Written down first: if the app dies halfway, the next launch knows what to undo.
        memory.pause = PauseRecord(reason: reason, until: until, devices: devices.reduce(into: []) { if !$0.contains($1) { $0.append($1) } })
        saveMemory(force: true)
        for device in active { heldLinks[device] = .paused }
        publish()
        isPauseIncomplete = true
        let result: Result<Void, any Error>
        do {
            for device in active { try await client.pause(device) }
            isPauseIncomplete = false
            try await fetch([.configuration, .connections], client)
            result = .success(())
        } catch {
            try? await fetch([.configuration, .connections], client)
            result = .failure(error)
        }
        for device in active { heldLinks[device] = nil }
        publish()
        try result.get()
    }

    /// - Parameter orAll: if this app hasn't paused anything, resume what was paused one by one or in the web interface.
    ///   That's what somebody means who presses "Resume", but not when a rule or a timed pause ends.
    func resumeServers(orAll: Bool = false) async throws {
        pauseChanges += 1
        defer { pauseChanges -= 1 }
        try await inTurn { try await resumePausedServers(orAll: orAll) }
    }

    private func resumePausedServers(orAll: Bool) async throws {
        let client = try connected()
        let known = state.peers
        var targets = memory.pause?.devices.filter { id in known.contains { $0.deviceID == id } } ?? []
        if targets.isEmpty, orAll { targets = known.filter(\.paused).map(\.deviceID) }
        for device in targets { try await client.resume(device) }
        if targets.isEmpty, orAll {
            for folder in state.configuration?.folders ?? [] where folder.paused { try await client.patchFolder(folder.id, ["paused": false]) }
        }
        memory.pause = nil
        isPauseIncomplete = false
        saveMemory(force: true)
        try await fetch([.configuration, .connections], client)
        publish()
    }

    public func rescan(folderID: String?) async throws {
        let client = try connected()
        // The request only returns when the scan is done, which can take an hour. Trouble shows at once.
        let scan = Task { try await client.scan(folderID) }
        let failure = await withTaskGroup(of: (any Error)?.self) { group in
            group.addTask {
                do { try await scan.value } catch { return error }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            // Syncthing goes on with it anyway. A few open requests like this one would leave no room for any others.
            scan.cancel()
            return first
        }
        // A folder that can't be read is already explained as a problem next to the folder.
        guard let failure else { return }
        if case SyncthingError.rejected = failure {
            try? await fetch(folderID.map { [.folder($0)] } ?? [.everything], client)
            publish()
            if folderID.flatMap({ state.folders[$0] })?.state == "error" || folderID == nil { return }
        }
        throw failure
    }

    // MARK: Folders

    public func addFolder(_ draft: FolderDraft) async throws {
        try await inTurn { try await add(draft) }
        connectServersQuietly()
    }

    private func add(_ draft: FolderDraft) async throws {
        let client = try connected()
        guard let me = state.myID else { throw SyncthingError.notRunning }
        let id = draft.id ?? memory.formerFolders.first { FolderPathCheck.isSamePlace($0.value, draft.path) }?.key ?? Self.newFolderID()
        if let existing = state.configuration?.folders.first(where: { $0.id == id }) {
            // Already here, and another server wants to take part.
            var updated = FolderDraft(makeFolder(existing))
            updated.serverIDs.formUnion(draft.serverIDs)
            updated.encryptionPassword = draft.encryptionPassword
            _ = try await change(updated)
            return
        }

        var body = (try? await client.folderDefaults())?.objectValue ?? [:]
        body.merge(draft.settings.patch(from: nil)) { $1 }
        body["id"] = .string(id)
        body["label"] = .string(draft.label)
        body["path"] = .string((draft.path as NSString).standardizingPath)
        body["type"] = .string(draft.direction.rawValue)
        let devices = try members(of: id, me: me, servers: draft.serverIDs, current: [], password: draft.encryptionPassword)
        body["devices"] = .array(devices.map(\.json))
        // Added paused, so nothing is sent before the ignore patterns are in place.
        body["paused"] = true
        state.adding.insert(id)
        defer { state.adding.remove(id) }
        try await client.putFolder(id, .object(body))
        do {
            let existing = try await client.ignores(id).ignore
            let missing = draft.ignorePatterns.filter { !existing.contains($0) }
            if !missing.isEmpty { try await client.setIgnores(id, existing + missing) }
            try await client.patchFolder(id, ["paused": false])
        } catch {
            try? await client.deleteFolder(id)
            try? await fetch([.everything], client)
            publish()
            throw friendlier(error)
        }
        state.adding.remove(id)
        memory.formerFolders[id] = nil
        memory.dismissedRequests.subtract(state.peers.map { IncomingRequest.id(folder: id, from: $0.deviceID) })
        saveMemory(force: true)
        await applyPasswords(devices, former: [])
        // It's added by now, whatever comes of this. Whoever hears that it failed would add it a second time.
        try? await fetch([.configuration, .folder(id), .pending], client)
        publish()
    }

    /// Who takes part in a folder, with a password for everyone who must only get encrypted data.
    private func members(of folder: String, me: DeviceID, servers: Set<DeviceID>, current: [FolderConfiguration.Member], password: String?) throws -> [FolderConfiguration.Member] {
        let untrusted = Set(state.peers.filter(\.untrusted).map(\.deviceID))
        let existing = current.first { !$0.encryptionPassword.isEmpty }?.encryptionPassword ?? memory.formerPasswords[folder]
        let wanted = password?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let wanted, !wanted.isEmpty, let existing, wanted != existing, current.contains(where: { !$0.encryptionPassword.isEmpty && servers.contains($0.deviceID) }) {
            throw ActionError("This folder is already encrypted with another password. To change it, stop syncing the folder with the untrusted server, delete the encrypted copy there, and share it again.")
        }
        let effective = wanted.flatMap { $0.isEmpty ? nil : $0 } ?? existing ?? commonPassword ?? Self.newPassword()

        // Members that stay keep what this app doesn't show, such as who introduced them.
        let staying = current.filter { $0.deviceID == me || servers.contains($0.deviceID) }
        let new = servers.subtracting(staying.map(\.deviceID)).sorted { $0.rawValue < $1.rawValue }.map { FolderConfiguration.Member(deviceID: $0) }
        let own = staying.contains { $0.deviceID == me } ? [] : [FolderConfiguration.Member(deviceID: me)]
        return (own + staying + new).map { member in
            var member = member
            if untrusted.contains(member.deviceID), member.encryptionPassword.isEmpty { member.encryptionPassword = effective }
            return member
        }
    }

    /// 150 random bits in groups that can be read out loud or copied from paper.
    static func newPassword() -> String {
        let letters = Array("abcdefghijkmnpqrstuvwxyz23456789")
        return (0..<6).map { _ in String((0..<5).map { _ in letters[Int.random(in: 0..<letters.count)] }) }.joined(separator: "-")
    }

    /// The password this app has already made for another folder. With a single one, there's only one thing to keep:
    /// a password that was never written down means a copy that can't be opened. Syncthing derives a different key from
    /// it for every folder. Passwords somebody came up with aren't used again, because others may know them.
    var commonPassword: String? {
        let inUse = (state.configuration?.folders ?? []).flatMap(\.devices).map(\.encryptionPassword) + memory.formerPasswords.values
        let counts = Dictionary(grouping: inUse.filter { $0.wholeMatch(of: /([a-z2-9]{5}-){5}[a-z2-9]{5}/) != nil }) { $0 }.mapValues(\.count)
        return counts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
    }

    public func encryptionPassword(_ folderID: String) async throws -> String? {
        state.configuration?.folders.first { $0.id == folderID }?.devices.first { !$0.encryptionPassword.isEmpty }?.encryptionPassword ?? memory.formerPasswords[folderID]
    }

    private func makeFolder(_ configured: FolderConfiguration) -> Folder {
        makeSnapshot().folder(configured.id) ?? Folder(id: configured.id, label: configured.label, path: configured.path)
    }

    public func updateFolder(_ draft: FolderDraft) async throws {
        guard let leaving = try await inTurn({ try await change(draft) }), let id = draft.id else { return }
        // Logging in to servers takes its time. Nobody else has to wait for that.
        let rest = await separate(leaving, from: draft.serverIDs, in: id)
        connectServersQuietly()
        if let rest { throw rest }
    }

    /// - Returns: who doesn't take part anymore, or `nil` if it's still the same ones.
    private func change(_ draft: FolderDraft) async throws -> Set<DeviceID>? {
        let client = try connected()
        guard let id = draft.id, let me = state.myID else { throw ActionError("That folder isn’t being synced anymore.") }
        let current = try member(id)
        var patch = draft.settings.patch(from: FolderSettings(current))
        if draft.label != current.label { patch["label"] = .string(draft.label) }
        if draft.direction.rawValue != current.type { patch["type"] = .string(draft.direction.rawValue) }
        // Lists are replaced as a whole, so this is always the complete one.
        let devices = try members(of: id, me: me, servers: draft.serverIDs, current: current.devices, password: draft.encryptionPassword)
        if devices != current.devices { patch["devices"] = .array(devices.map(\.json)) }
        let leaving = Set(current.devices.map(\.deviceID)).subtracting(devices.map(\.deviceID))
        rememberPassword(of: current, leaving: leaving)
        if !patch.isEmpty { try await client.patchFolder(id, .object(patch)) }
        await applyPasswords(devices, former: current.devices)
        try await fetch([.configuration, .folder(id)], client)
        publish()
        return devices == current.devices ? nil : leaving
    }

    private func rememberPassword(of folder: FolderConfiguration, leaving: Set<DeviceID>) {
        guard let password = folder.devices.first(where: { leaving.contains($0.deviceID) && !$0.encryptionPassword.isEmpty })?.encryptionPassword else { return }
        memory.formerPasswords[folder.id] = password
        saveMemory(force: true)
    }

    public func removeFolder(_ id: String) async throws {
        let client = try connected()
        let folder = try? member(id)
        if let folder { rememberPassword(of: folder, leaving: Set(folder.devices.map(\.deviceID))) }
        try await client.deleteFolder(id)
        memory.folderSizes[id] = nil
        memory.knownConflicts[id] = nil
        memory.gitHandoffs.removeAll { $0.handoff.folderID == id }
        memory.gitDiscovery[id] = nil
        gitAutomation[id] = nil
        gitIncludeFiles[id] = nil
        // The servers go on syncing the folder with each other: removing it here only concerns this Mac. They also
        // offer it to this Mac again, the next time they connect.
        if let folder {
            memory.formerFolders[id] = makeFolder(folder).path
            memory.dismissedRequests.formUnion(folder.devices.map { IncomingRequest.id(folder: id, from: $0.deviceID) })
        }
        saveMemory(force: true)
        try await fetch([.configuration], client)
        publish()
    }

    public func setFolder(_ id: String, paused: Bool) async throws {
        if paused { invalidateGitChecks(folderID: id) }
        let client = try connected()
        try await client.patchFolder(id, ["paused": .bool(paused)])
        try await fetch([.configuration], client)
        publish()
    }

    public func moveFolder(_ id: String, to path: String) async throws {
        let client = try connected()
        // Folders picked in a dialog end with a slash.
        let path = (path as NSString).standardizingPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { throw ActionError("There’s no folder at that location.") }
        try await client.patchFolder(id, ["path": .string(path)])
        try await fetch([.configuration, .folder(id)], client)
        publish()
    }

    public func restoreMarker(_ folderID: String) async throws {
        let client = try connected()
        let folder = makeFolder(try member(folderID))
        var isDirectory: ObjCBool = false
        // Never create the folder itself: an empty one would tell the server that everything was deleted.
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ActionError("“\(folder.name)” isn’t at \(folder.path) anymore. If it’s on an external disk, connect the disk first.")
        }
        try FileManager.default.createDirectory(at: folder.url.appending(path: ".stfolder"), withIntermediateDirectories: false)
        try? await client.scan(folderID)
        try await fetch([.folder(folderID)], client)
        publish()
    }

    public func revertLocalChanges(_ folderID: String) async throws {
        let client = try connected()
        try await client.revertLocalChanges(folderID)
        try await fetch([.folder(folderID)], client)
        publish()
    }

    public func overrideServerChanges(_ folderID: String) async throws {
        let client = try connected()
        try await client.overrideRemoteChanges(folderID)
        try await fetch([.folder(folderID)], client)
        publish()
    }

    public func ignorePatterns(_ folderID: String) async throws -> [String] { try await connected().ignores(folderID).ignore }

    public func setIgnorePatterns(_ folderID: String, _ patterns: [String]) async throws {
        try await inTurn {
            let client = try connected()
            var protected = patterns
            if memory.gitDiscovery[folderID]?.enabled == true {
                protected = try GitHandoffRule.all.protecting(protected)
            } else {
                for record in memory.gitHandoffs.reversed() where record.handoff.folderID == folderID {
                    protected = try GitHandoffRule(path: record.handoff.path).protecting(protected)
                }
            }
            do { try await client.setIgnores(folderID, protected) } catch { throw friendlier(error) }
            try await fetch([.folder(folderID)], client)
            publish()
        }
    }

    private func friendlier(_ error: any Error) -> any Error {
        if case SyncthingError.rejected(_, let message) = error, message.contains("in ignore file") { return ActionError(FolderFailure.humanIgnoreError(message)) }
        return error
    }

    public func failedItems(_ folderID: String?) async throws -> [FailedItem] {
        let client = try connected()
        var items: [FailedItem] = []
        for (id, status) in state.folders.sorted(by: { $0.key < $1.key }) where status.errors > 0 && (folderID == nil || folderID == id) {
            items += try await client.folderErrors(id).filter { !state.isWaiting($0, in: id) }.map { $0.item(in: id) }
        }
        return items
    }

    public func pendingItems(limit: Int) async throws -> [PendingItem] {
        let client = try connected()
        var items: [DeviceID?: [PendingItem]] = [:]
        func room(for destination: DeviceID?) -> Int { limit - (items[destination]?.count ?? 0) }
        for folder in state.configuration?.folders ?? [] where !folder.paused {
            if folder.type != Folder.Direction.sendOnly.rawValue, let status = state.folders[folder.id], status.need.items > 0, room(for: nil) > 0 {
                let need = try await client.need(folder.id, limit: limit)
                // What can't be written has a list of its own.
                let failing = Set((state.fileErrors[folder.id] ?? []).filter { !state.isWaiting($0, in: folder.id) }.map(\.path))
                let waiting = (need.progress + need.queued + need.rest).filter { !failing.contains($0.name) }
                items[nil, default: []] += waiting.prefix(room(for: nil)).map { PendingItem(folderID: folder.id, path: $0.name, bytes: $0.size, isDeletion: $0.deleted, destination: nil) }
            }
            for (device, completion) in state.completion[folder.id] ?? [:] where completion.need.items > 0 && completion.remoteState != "notSharing" && room(for: device) > 0 {
                let need = try await client.remoteNeed(folder: folder.id, device: device, limit: room(for: device))
                items[device, default: []] += need.map { PendingItem(folderID: folder.id, path: $0.name, bytes: $0.size, isDeletion: $0.deleted, destination: device) }
            }
        }
        return ([nil] + state.peers.map(\.deviceID)).flatMap { items[$0] ?? [] }
    }

    static func newFolderID() -> String {
        let letters = Array("abcdefghijkmnopqrstuvwxyz234567")
        func part() -> String { String((0..<5).map { _ in letters.randomElement() ?? "a" }) }
        return part() + "-" + part()
    }

    // MARK: Servers

    public func addServer(_ draft: ServerDraft) async throws {
        let client = try connected()
        if draft.id == state.myID { throw ActionError("That’s this Mac’s own device ID. Enter the ID of your server.") }
        if state.peers.contains(where: { $0.deviceID == draft.id }) { return try await updateServer(draft) }

        var body = (try? await client.deviceDefaults())?.objectValue ?? [:]
        body["deviceID"] = .string(draft.id.rawValue)
        body["name"] = .string(draft.name)
        body["addresses"] = .array(Self.addresses(draft.addresses).map(JSONValue.string))
        body["compression"] = .string(draft.compression)
        body["maxRecvKbps"] = .int(Int64(draft.limits.download))
        body["maxSendKbps"] = .int(Int64(draft.limits.upload))
        body["autoAcceptFolders"] = .bool(draft.acceptsFoldersAutomatically && !draft.isUntrusted)
        // Syncthing itself then refuses to send this device anything that isn't encrypted.
        body["untrusted"] = .bool(draft.isUntrusted)
        try await inTurn {
            // Added during a pause, it joins the pause.
            body["paused"] = .bool(memory.pause != nil)
            try await client.putDevice(draft.id, .object(body))
            memory.pause?.devices.append(draft.id)
            saveMemory(force: true)
            settle(for: 25)
            try await fetch([.configuration, .pending], client)
        }
        publish()
    }

    private static func addresses(_ list: [String]) -> [String] {
        let cleaned = list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return cleaned.isEmpty ? ["dynamic"] : cleaned
    }

    public func updateServer(_ draft: ServerDraft) async throws {
        let client = try connected()
        guard let current = state.peers.first(where: { $0.deviceID == draft.id }) else { throw ActionError("That server isn’t set up anymore.") }
        var patch: [String: JSONValue] = [:]
        if draft.name != current.name { patch["name"] = .string(draft.name) }
        let addresses = Self.addresses(draft.addresses)
        if addresses != current.addresses {
            patch["addresses"] = .array(addresses.map(JSONValue.string))
            settle(for: 25)
        }
        if draft.limits.download != current.maxRecvKbps { patch["maxRecvKbps"] = .int(Int64(draft.limits.download)) }
        if draft.limits.upload != current.maxSendKbps { patch["maxSendKbps"] = .int(Int64(draft.limits.upload)) }
        if draft.acceptsFoldersAutomatically != current.autoAcceptFolders { patch["autoAcceptFolders"] = .bool(draft.acceptsFoldersAutomatically) }
        if draft.compression != current.compression { patch["compression"] = .string(draft.compression) }
        if draft.isUntrusted != current.untrusted {
            guard state.configuration?.folders.contains(where: { $0.devices.contains { $0.deviceID == draft.id } }) == false else {
                throw ActionError("Stop syncing all folders with “\(current.name)” first. A readable copy that’s already there doesn’t become encrypted, and the other way around.")
            }
            patch["untrusted"] = .bool(draft.isUntrusted)
        }
        if !patch.isEmpty { try await client.patchDevice(draft.id, .object(patch)) }
        try await fetch([.configuration], client)
        publish()
    }

    public func removeServer(_ id: DeviceID, undoingSetUp: Bool) async throws {
        let client = try connected()
        if undoingSetUp {
            guard let target = memory.sshTargets[id] else { throw ActionError("SyncBar doesn’t know how to log in to this server.") }
            for try await _ in await provisioner.undoSetUp(of: target, on: id, for: state.myID) {}
        }
        let name = state.peers.first { $0.deviceID == id }?.name ?? id.short
        let others = await disconnectOthers(from: id)
        for folder in state.configuration?.folders ?? [] { rememberPassword(of: folder, leaving: [id]) }
        try await client.deleteDevice(id)
        memory.sshTargets[id] = nil
        memory.gitHandoffs.removeAll { $0.handoff.serverID == id }
        for (folder, settings) in memory.gitDiscovery where settings.serverID == id {
            memory.gitDiscovery[folder] = nil
            gitAutomation[folder] = nil
            gitIncludeFiles[folder] = nil
        }
        resetStuckProbes(for: id)
        memory.directShares = memory.directShares.filter { $0.on != id && $0.with != id }
        memory.pause?.devices.removeAll { $0 == id }
        if memory.pause?.devices.isEmpty == true { memory.pause = nil }
        saveMemory(force: true)
        try await fetch([.configuration], client)
        publish()
        if !others.isEmpty {
            throw PartialSuccess(title: "This Mac doesn’t sync with “\(name)” anymore",
                                 message: "But \(others.formatted()) may still do so, because SyncBar couldn’t log in there. It tries again the next time \(others.formatted()) \(others.count == 1 ? "connects" : "connect"). You can also remove “\(name)” in Syncthing on \(others.formatted()).")
        }
    }

    public func setServer(_ id: DeviceID, paused: Bool) async throws {
        if paused { invalidateGitChecks() }
        let client = try connected()
        // It would be resumed again a moment later.
        while redialing.contains(id) { try await Task.sleep(for: .milliseconds(50)) }
        if paused { try await client.pause(id) } else {
            try await client.resume(id)
            settle(for: 15)
        }
        try await fetch([.configuration, .connections], client)
        publish()
    }

    public func reconnect(_ id: DeviceID) async throws {
        let isStale = makeSnapshot().server(id)?.link == .offline(.staleConnection)
        settle(for: 20)
        // Only the server can drop the connection that is in the way. If that doesn't work, it will by itself, later.
        if isStale { try? await redialFromServer(id) }
        try await redial(id)
        publish()
    }

    /// Makes the server drop all its connections with this Mac.
    private func redialFromServer(_ id: DeviceID) async throws {
        guard let mac = state.myID, let target = memory.sshTargets[id] else { return }
        try await provisioner.withDaemon(on: target, mayAsk: true) { client in
            // Somebody may have paused this Mac there. That's not for us to undo.
            guard try await client.status().myID == id, try await client.configuration().devices.contains(where: { $0.deviceID == mac && !$0.paused }) else { return }
            try await client.redial(mac)
        }
    }

    /// Makes Syncthing drop the connection, if there is one, and connect again right away.
    func redial(_ id: DeviceID) async throws {
        let client = try connected()
        guard !redialing.contains(id), state.peers.contains(where: { $0.deviceID == id && !$0.paused }) else { return }
        pauseChanges += 1
        redialing.insert(id)
        // That it's paused for a moment is nobody's business.
        heldLinks[id] = makeSnapshot().server(id)?.link
        defer {
            pauseChanges -= 1
            redialing.remove(id)
            heldLinks[id] = nil
        }
        try await client.redial(id)
        // Somebody pressed Pause in the meantime.
        if memory.pause?.devices.contains(id) == true { try await client.pause(id) }
        try await fetch([.configuration, .connections], client)
    }

    /// Makes sure that new encryption passwords are used, see `SyncthingClient.redial`.
    private func applyPasswords(_ devices: [FolderConfiguration.Member], former: [FolderConfiguration.Member]) async {
        for device in devices where !device.encryptionPassword.isEmpty {
            guard former.first(where: { $0.deviceID == device.deviceID })?.encryptionPassword != device.encryptionPassword, state.isConnected(device.deviceID) else { continue }
            settle(for: 25)
            try? await redial(device.deviceID)
        }
    }

    public func sshHosts() async -> [SSHHost] { await provisioner.hosts() }
    public func setUpServer(_ request: ServerSetupRequest) async -> AsyncThrowingStream<ServerSetupEvent, any Error> {
        let events = await provisioner.setUp(request)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in events {
                        // Remembered, so this server can later be connected to others without asking again.
                        if case .completed(let result) = event { remember(request.target, for: result.deviceID) }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { reason in if case .cancelled = reason { task.cancel() } }
        }
    }
    public func manualServerCommands(_ request: ServerSetupRequest) async -> String { await provisioner.manualCommands(request) }

    // MARK: Requests

    public func accept(_ request: IncomingRequest, path: String?, password: String?) async throws {
        switch request {
        case .device(let id, let name, _):
            try await addServer(ServerDraft(id: id, name: name))
        case .folder(let id, let label, let server, let serverName, let isEncrypted):
            if path == nil, !(state.configuration?.folders.contains { $0.id == id } ?? false) { throw ActionError("Choose where the folder should go.") }
            if isEncrypted, password?.isEmpty ?? true { throw ActionError("\(serverName) only has an encrypted copy. Enter the folder’s password to read it.") }
            try await inTurn {
                // Sharing without a password would send readable files to a server that isn't meant to have any.
                let wasTrusted = isEncrypted ? try await distrust(server, name: serverName) : false
                do { try await add(FolderDraft(id: id, label: label, path: path ?? "", serverIDs: [server], encryptionPassword: password)) } catch {
                    if wasTrusted { await trustAgain(server) }
                    throw error
                }
            }
            connectServersQuietly()
        }
    }

    /// - Returns: whether the server was trusted before.
    private func distrust(_ server: DeviceID, name: String) async throws -> Bool {
        let client = try connected()
        guard state.peers.first(where: { $0.deviceID == server })?.untrusted == false else { return false }
        // Syncthing would silently stop sharing these.
        let readable = (state.configuration?.folders ?? []).filter { $0.devices.contains { $0.deviceID == server && $0.encryptionPassword.isEmpty } }.map { $0.label.isEmpty ? $0.id : $0.label }
        guard readable.isEmpty else {
            throw ActionError("\(name) also has readable copies of \(readable.map { "“\($0)”" }.formatted()), and a server can only have one kind. To add this folder, stop syncing \(readable.count == 1 ? "that one" : "those") with \(name) first.")
        }
        try await client.patchDevice(server, ["untrusted": true])
        try await fetch([.configuration], client)
        return true
    }

    /// If nothing came of it. Otherwise, whatever is shared with the server later would be encrypted there.
    private func trustAgain(_ server: DeviceID) async {
        guard let client = try? connected(), let now = try? await client.configuration(), !now.folders.contains(where: { $0.devices.contains { $0.deviceID == server } }) else { return }
        try? await client.patchDevice(server, ["untrusted": false])
        try? await fetch([.configuration], client)
        publish()
    }

    public func dismiss(_ request: IncomingRequest) async throws {
        let client = try connected()
        // Syncthing forgets a dismissal as soon as the other side asks again, usually within a minute.
        memory.dismissedRequests.insert(request.id)
        saveMemory(force: true)
        switch request {
        case .device(let id, _, _): try? await client.dismissPendingDevice(id)
        case .folder(let id, _, let server, _, _): try? await client.dismissPendingFolder(id, from: server)
        }
        try await fetch([.pending], client)
        publish()
    }

    public func trafficHistory(days: Int) -> [TrafficDay] { memory.traffic.history(days: days, until: .now) }

    /// The daemon goes on without the app, so whatever the app did on its own account is undone. What the
    /// user did, such as pressing Pause, stays.
    public func prepareToQuit() async {
        await stopPolicies()
        // Out of time if a policy never got an answer. What it has done is written down for the next launch.
        if phase == .running, !Task.isCancelled {
            if memory.pause?.isAutomatic == true { try? await resumeServers() }
            if !settings.slowMode.isOn, let normal = memory.limitsBeforeSlowMode {
                if (try? await setLimits(normal)) != nil { memory.limitsBeforeSlowMode = nil }
            }
        }
        saveMemory(force: true)
        await GitHandoffTransport.closeConnections()
        await provisioner.closeConnections()
    }
}

extension FolderConfiguration.Member {
    var json: JSONValue { ["deviceID": .string(deviceID.rawValue), "introducedBy": .string(introducedBy), "encryptionPassword": .string(encryptionPassword)] }
}
