import Foundation

extension SyncSession {
    public func enableGitHandoff(_ handoff: GitHandoff) async throws {
        try beginGitCheck(handoff)
        defer { gitBusy.remove(handoff.id) }
        do {
            try Task.checkCancellation()
            guard !isQuitting, !memory.gitHandoffs.contains(where: {
                $0.handoff.folderID == handoff.folderID && $0.handoff.path == handoff.path
            }) else {
                throw ActionError("Check the existing Git Handoff settings for this repository.")
            }
            let scope = try await setupAccess(handoff)
            let locations = scope.access
            if let settings = memory.gitDiscovery[handoff.folderID], settings.enabled, settings.createsCheckouts == true {
                async let here = GitDiscovery.paths(root: locations.localRoot, target: nil, run: runGitHandoff)
                async let there = GitDiscovery.paths(root: locations.remoteRoot, target: locations.target, run: runGitHandoff)
                let (mac, server) = try await (here.contains(handoff.path), there.contains(handoff.path))
                if mac != server {
                    try await createGitCheckout(handoff, fromMac: mac, settings: settings, explicit: true)
                    return
                }
            }
            let pair = GitHandoffPair(locations, path: handoff.path, run: runGitHandoff, runFramed: runGitFramed,
                                      runStream: runGitStream, exclusions: scope.exclusions)
            let initial = try await pair.read(preflight: true)
            let baseline = try initial.common()
            // Setup never chooses a winner. Only install exclusions after both copies pass.
            _ = try await handoffAccess(handoff, installing: true, expected: locations)
            guard try await pair.read() == initial else {
                throw ActionError("The checkout changed during setup. Keep the .git exclusions and check both copies before retrying.")
            }
            let record = GitHandoffRecord(handoff: handoff, access: locations, localIdentity: initial.local.identity,
                                          remoteIdentity: initial.remote.identity, baseline: baseline)
            var discovery = memory.gitDiscovery
            discovery[handoff.folderID]?.excluded.remove(handoff.path)
            try saveHandoffs(memory.gitHandoffs + [record], discovery: discovery)
            gitAutomation[handoff.folderID]?.skipped[handoff.path] = nil
            // The new ignore rules can trigger a rescan on either device.
            gitChecks[handoff.id] = GitHandoffStatus(handoff: handoff, phase: .waiting,
                message: "Waiting for both devices to finish scanning. SyncBar will check again automatically.",
                local: baseline.revision, remote: baseline.revision)
            publish()
            await reconcile(record, allowTransfer: false)
        }
    }

    public func disableGitHandoff(_ handoff: GitHandoff) async throws {
        try beginGitCheck(handoff)
        defer { gitBusy.remove(handoff.id) }
        do {
            var discovery = memory.gitDiscovery
            if discovery[handoff.folderID] == nil, let record = memory.gitHandoffs.first(where: { $0.handoff == handoff }) {
                discovery[handoff.folderID] = GitDiscoverySettings(serverID: handoff.serverID, access: record.access, enabled: false)
            }
            discovery[handoff.folderID]?.excluded.insert(handoff.path)
            try saveHandoffs(memory.gitHandoffs.filter { $0.handoff != handoff }, discovery: discovery)
            gitAutomation[handoff.folderID]?.skipped[handoff.path] = nil
            gitChecks[handoff.id] = nil
            gitDigests[handoff.id] = nil
            gitFailures[handoff.id] = nil
            // Keep both exclusions and all local recovery data. Removing them would
            // immediately put independent Git databases back into two-way file sync.
            publish()
        }
    }

    public func checkGitHandoff(_ handoff: GitHandoff) async throws {
        try beginGitCheck(handoff)
        defer { gitBusy.remove(handoff.id) }
        guard let record = memory.gitHandoffs.first(where: { $0.handoff == handoff }) else {
            throw ActionError("Git Handoff is off for this repository.")
        }
        await reconcile(record, allowTransfer: true)
    }

    private func beginGitCheck(_ handoff: GitHandoff) throws {
        try Task.checkCancellation()
        guard gitBusy.insert(handoff.id).inserted else {
            throw ActionError("This repository is being checked. Wait for it to finish and try again.")
        }
    }

    // Pause must never queue behind hashing, SSH or an object transfer. Invalidate
    // the check even if sync has already resumed by the time the helper returns.
    func invalidateGitChecks(folderID: String? = nil) {
        gitSetupEpoch += 1
        for record in memory.gitHandoffs where folderID == nil || record.handoff.folderID == folderID {
            gitChecks[record.handoff.id] = nil
        }
    }

    private func verifyAccess(_ record: GitHandoffRecord) async throws -> [String] {
        try Task.checkCancellation()
        guard !isQuitting, memory.gitHandoffs.contains(record), memory.sshTargets[record.handoff.serverID] == record.access.target else {
            throw ActionError("The server or handoff settings changed. Check both devices before continuing.")
        }
        let exclusions = try await checkHandoffExclusions(record.handoff, expected: record.access)
        guard gitChecks[record.handoff.id]?.phase == .checking else { throw GitHandoffWait() }
        return exclusions
    }

    func reconcile(_ record: GitHandoffRecord, allowTransfer: Bool, checked: GitHandoffPair.State? = nil,
                   observedAt: Date = .now, exclusions: [String] = []) async {
        let handoff = record.handoff
        var observed: GitHandoffPair.State?
        // A different repository may spend minutes transferring after this
        // checkout was read. Never give that old observation a fresh Ready time.
        var verifiedAt = observedAt
        func report(_ phase: GitHandoffStatus.Phase, _ message: String) {
            gitChecks[handoff.id] = GitHandoffStatus(handoff: handoff, phase: phase, message: message,
                local: observed?.local.git.revision, remote: observed?.remote.git.revision,
                checkedAt: phase == .checking ? nil : (phase == .ready ? verifiedAt : .now))
            publish()
        }
        if checked == nil { report(.checking, "Checking saved files, branch, commits and staged changes on both devices…") }
        do {
            let rules = checked == nil ? try await verifyAccess(record) : exclusions
            let pair = GitHandoffPair(record.access, path: handoff.path, run: runGitHandoff, runFramed: runGitFramed,
                                      runStream: runGitStream, exclusions: rules)
            let current: GitHandoffPair.State
            if let checked { current = checked } else { current = try await pair.read() }
            observed = current
            guard gitChecks[handoff.id]?.phase == .checking else { throw GitHandoffWait() }
            let plan = try current.plan(since: record, compareWithSender: true)
            switch plan {
            case .waiting:
                report(.waiting, GitHandoffPair.State.filesDiffer)
                return
            case .ready: break
            case .send, .receive:
                guard allowTransfer else {
                    report(.waiting, "Git changed during setup. Check again before switching devices.")
                    return
                }
                let sending = plan == .send
                let sender = sending ? pair.local : pair.remote
                let receiver = sending ? pair.remote : pair.local
                let source = sending ? current.local : current.remote
                let destination = sending ? current.remote : current.local
                try await sender.transfer(source, to: receiver, expecting: destination, baseline: record.baseline) {
                    guard try await self.verifyAccess(record) == rules else { throw GitHandoffWait() }
                }
                guard try await verifyAccess(record) == rules else { throw GitHandoffWait() }
                verifiedAt = .now
                let latest = try await pair.read()
                observed = latest
                guard try latest.plan(since: record) == .ready, latest.local.git == source.git,
                      latest.local.files == source.files else {
                    throw ActionError("Changes arrived during handoff. Stop editing and compare both devices before switching.")
                }
            }
            guard gitChecks[handoff.id]?.phase == .checking else { throw GitHandoffWait() }
            guard let index = memory.gitHandoffs.firstIndex(of: record), let observed else { return }
            let baseline = try observed.common()
            if record.baseline != baseline || record.localIdentity != observed.local.identity || record.remoteIdentity != observed.remote.identity {
                var records = memory.gitHandoffs
                records[index].baseline = baseline
                records[index].localIdentity = observed.local.identity
                records[index].remoteIdentity = observed.remote.identity
                try saveHandoffs(records)
            }
            gitFailures[handoff.id] = nil
            report(.ready, "The active branch, commit, staging and saved files matched. Other branches and stashes stay local.")
        } catch {
            let waiting = error is GitHandoffWait || error is GitFileMismatch
            if !waiting { deferGitRetry(handoff) }
            report(waiting ? .waiting : .blocked, error.localizedDescription)
        }
    }

    func handoffStatuses(in snapshot: SyncSnapshot, now: Date) -> [GitHandoffStatus] {
        memory.gitHandoffs.map { record in
            let handoff = record.handoff
            let status = gitChecks[handoff.id]
            if let status, status.phase != .ready { return status }
            if let status, let checked = status.checkedAt, now.timeIntervalSince(checked) < 75,
               phase == .running, let folder = snapshot.folder(handoff.folderID), !folder.isPaused,
               folder.state == .upToDate, folder.failedItems == 0, snapshot.server(handoff.serverID)?.isConnected == true,
               memory.sshTargets[handoff.serverID] == record.access.target {
                return status
            }
            return GitHandoffStatus(handoff: handoff, phase: .waiting,
                message: "Wait for both devices to finish syncing, then check again before switching.",
                local: status?.local, remote: status?.remote, checkedAt: status?.checkedAt)
        }
    }
}

struct GitHandoffWait: LocalizedError, Sendable {
    var errorDescription: String? { "Wait for this folder to finish syncing on both devices." }
}
