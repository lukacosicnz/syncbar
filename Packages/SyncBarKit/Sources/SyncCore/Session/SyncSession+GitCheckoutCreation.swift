import Foundation

extension SyncSession {
    public func setGitCheckoutCreation(folderID: String, enabled: Bool) async throws {
        guard var settings = memory.gitDiscovery[folderID], settings.enabled else {
            throw ActionError("Turn on automatic Git Handoff for this folder first.")
        }
        if enabled {
            try await waitForBackgroundGitFolder(folderID)
            guard !gitBatchFolders.contains(folderID) else { throw ActionError("Wait for the folder check to finish.") }
            let root = GitHandoff(folderID: folderID, serverID: settings.serverID, path: "")
            _ = try await automaticAccess(root, expected: settings.access)
            guard memory.gitDiscovery[folderID] == settings else { throw GitHandoffWait() }
        }
        settings.createsCheckouts = enabled
        var discovery = memory.gitDiscovery
        discovery[folderID] = settings
        try saveHandoffs(memory.gitHandoffs, discovery: discovery)
        gitSetupEpoch += 1
        gitScans[folderID] = nil
        publish()
        if enabled {
            do { try await scanGitFolder(folderID, manual: true, allowTransfer: false, createMissing: true) }
            catch is GitHandoffWait { /* The next automatic scan will retry. */ }
        }
    }

    private func creationAccess(_ h: GitHandoff, settings: GitDiscoverySettings, epoch: Int,
                                explicit: Bool, checkConflicts: Bool, submodules: [String] = []) async throws -> GitFolderAccess {
        func validate() throws {
            try Task.checkCancellation()
            guard !isQuitting, phase == .running, epoch == gitSetupEpoch, settings.enabled,
                  settings.createsCheckouts == true, settings.serverID == h.serverID,
                  settings == memory.gitDiscovery[h.folderID], explicit || !settings.excluded.contains(h.path),
                  !memory.gitHandoffs.contains(where: { $0.handoff.folderID == h.folderID && $0.handoff.path == h.path })
            else { throw GitHandoffWait() }
            guard !hasConflict(in: h) else { throw ActionError("Resolve file conflicts in Activity before setup.") }
        }
        try validate()
        let paths = [h.path] + submodules.map { h.child($0).path }
        let scope = try await automaticAccess(h, expected: settings.access, candidates: paths, forCreation: checkConflicts)
        try validate()
        try validateSubmodules(submodules, of: h, access: settings.access)
        guard scope.indexed == Set(paths) else {
            throw ActionError("Wait for the directory to sync to both devices and check the folder’s ignore rules.")
        }
        return scope
    }

    /// The destination has no Git database. An up-to-date share alone is
    /// insufficient. Verify the source and the prospective checkout, then
    /// recheck the actual pair before saving the first agreed checkpoint.
    func createGitCheckout(_ h: GitHandoff, fromMac: Bool, settings: GitDiscoverySettings, explicit: Bool = false) async throws {
        _ = try GitHandoffRule(path: h.path)
        let epoch = gitSetupEpoch
        let scope = try await creationAccess(h, settings: settings, epoch: epoch, explicit: explicit, checkConflicts: true)
        let pair = handoffPair(h, access: scope.access, exclusions: scope.exclusions)
        let sender = fromMac ? pair.local : pair.remote
        let receiver = fromMac ? pair.remote : pair.local
        let avoid = fromMac ? scope.remoteShares : scope.localShares
        let source = try await sender.createCheckout(on: receiver, avoiding: avoid) { submodules in
            let latest = try await self.creationAccess(h, settings: settings, epoch: epoch, explicit: explicit,
                                                       checkConflicts: true, submodules: submodules)
            guard latest.exclusions == scope.exclusions, (fromMac ? latest.remoteShares : latest.localShares) == avoid else {
                throw GitHandoffWait()
            }
        }
        let observedAt = Date.now
        let current = try await pair.read()
        let baseline = try current.common()
        guard (fromMac ? current.local : current.remote) == source else {
            throw ActionError("Changes arrived during setup. Check both copies before switching devices.")
        }
        let latest = try await creationAccess(h, settings: settings, epoch: epoch, explicit: explicit,
                                              checkConflicts: false, submodules: current.submodulePaths)
        guard latest.exclusions == scope.exclusions else { throw GitHandoffWait() }
        let record = GitHandoffRecord(handoff: h, access: scope.access, localIdentity: current.local.identity,
                                      remoteIdentity: current.remote.identity, baseline: baseline, agreedBranches: current.agreements())
        var discovery = memory.gitDiscovery
        discovery[h.folderID]?.excluded.remove(h.path)
        try saveHandoffs(memory.gitHandoffs + [record], discovery: discovery)
        gitFailures[h.id] = nil
        gitRetryAfter[h.id] = nil
        gitAutomation[h.folderID]?.skipped[h.path] = nil
        gitAutomation[h.folderID]?.unindexed.remove(h.path)
        gitChecks[h.id] = GitHandoffStatus(handoff: h, phase: .ready,
            message: "Created the missing checkout. " + current.readyMessage,
            local: baseline.revision, remote: baseline.revision, checkedAt: observedAt, submodules: current.submodulePaths)
        publish()
    }
}
