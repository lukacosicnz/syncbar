import Foundation

extension SyncSession {
    public func enableGitHandoff(_ handoff: GitHandoff) async throws {
        try await beginGitCheck(handoff)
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
            let pair = handoffPair(handoff, access: locations, exclusions: scope.exclusions)
            let initial = try await pair.read(preflight: true)
            let baseline = try initial.common(allowPendingBranches: true)
            try validateSubmodules(initial.submodulePaths, of: handoff, access: locations)
            // Setup never chooses a winner. Only install exclusions after both copies pass.
            _ = try await handoffAccess(handoff, installing: true, expected: locations)
            guard try await pair.read() == initial else {
                throw ActionError("The checkout changed during setup. Keep the .git exclusions and check both copies before retrying.")
            }
            try validateSubmodules(initial.submodulePaths, of: handoff, access: locations)
            let record = GitHandoffRecord(handoff: handoff, access: locations, localIdentity: initial.local.identity,
                                          remoteIdentity: initial.remote.identity, baseline: baseline, agreedBranches: initial.agreements())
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
        try await beginGitCheck(handoff)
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
            gitEpochs[handoff.id, default: 0] += 1
            gitRetryAfter[handoff.id] = nil
            gitDigests[handoff.id] = nil
            gitFailures[handoff.id] = nil
            // Keep both exclusions and all local recovery data. Removing them would
            // immediately put independent Git databases back into two-way file sync.
            publish()
        }
    }

    public func checkGitHandoff(_ handoff: GitHandoff) async throws {
        try await checkGitHandoff(handoff, silent: false, background: false)
    }

    func checkGitHandoff(_ handoff: GitHandoff, silent: Bool, background: Bool) async throws {
        try await beginGitCheck(handoff, background: background)
        defer {
            gitBusy.remove(handoff.id)
            if background { finishBackgroundGitCheck(id: handoff.id) }
        }
        guard let record = memory.gitHandoffs.first(where: { $0.handoff == handoff }) else {
            throw ActionError("Git Handoff is off for this repository.")
        }
        await reconcile(record, allowTransfer: true, silent: silent)
    }

    func waitForBackgroundGitCheck(id: String) async throws {
        while gitBackgroundBusy.contains(id) {
            try Task.checkCancellation()
            await withCheckedContinuation { continuation in
                gitBackgroundWaiters["h:\(id)", default: []].append(continuation)
            }
        }
        try Task.checkCancellation()
    }

    func waitForBackgroundGitFolder(_ folderID: String) async throws {
        while gitBackgroundFolders.contains(folderID) {
            try Task.checkCancellation()
            await withCheckedContinuation { continuation in
                gitBackgroundWaiters["f:\(folderID)", default: []].append(continuation)
            }
        }
        try Task.checkCancellation()
    }

    func finishBackgroundGitCheck(id: String) {
        gitBackgroundBusy.remove(id)
        let waiters = gitBackgroundWaiters.removeValue(forKey: "h:\(id)") ?? []
        for waiter in waiters { waiter.resume() }
    }

    func finishBackgroundGitFolder(_ folderID: String) {
        gitBackgroundFolders.remove(folderID)
        let waiters = gitBackgroundWaiters.removeValue(forKey: "f:\(folderID)") ?? []
        for waiter in waiters { waiter.resume() }
    }

    private func beginGitCheck(_ handoff: GitHandoff, background: Bool = false) async throws {
        if !background { try await waitForBackgroundGitCheck(id: handoff.id) }
        try Task.checkCancellation()
        guard gitBusy.insert(handoff.id).inserted else {
            throw ActionError("This repository is being checked. Wait for it to finish and try again.")
        }
        if background { gitBackgroundBusy.insert(handoff.id) }
    }

    // Pause must never queue behind hashing, SSH or an object transfer. Invalidate
    // the check even if sync has already resumed by the time the helper returns.
    func invalidateGitChecks(folderID: String? = nil) {
        gitSetupEpoch += 1
        for record in memory.gitHandoffs where folderID == nil || record.handoff.folderID == folderID {
            gitEpochs[record.handoff.id, default: 0] += 1
            gitChecks[record.handoff.id] = nil
            gitRetryAfter[record.handoff.id] = nil
        }
    }

    /// No approval survives a pause, a replacement enrollment, a disk change in this
    /// checkout or a change of server. Recheck after every suspension before publishing local progress.
    private func validateCheck(_ record: GitHandoffRecord, token: Int) throws {
        try Task.checkCancellation()
        guard !isQuitting, phase == .running, memory.gitHandoffs.contains(record),
              memory.sshTargets[record.handoff.serverID] == record.access.target,
              gitBusy.contains(record.handoff.id),
              (gitEpochs[record.handoff.id] ?? 0) == token else { throw GitHandoffWait() }
    }

    private func verifyAccess(_ record: GitHandoffRecord, token: Int, matching rules: [String]? = nil, submodules: [String] = []) async throws -> [String] {
        try validateCheck(record, token: token)
        let exclusions = try await checkHandoffExclusions(record.handoff, expected: record.access, submodules: submodules)
        try validateCheck(record, token: token)
        try validateSubmodules(submodules, of: record.handoff, access: record.access)
        guard rules == nil || rules == exclusions else { throw GitHandoffWait() }
        return exclusions
    }

    private func replaceRecord(_ record: GitHandoffRecord, with updated: GitHandoffRecord, token: Int) throws {
        try validateCheck(record, token: token)
        guard updated != record, let index = memory.gitHandoffs.firstIndex(of: record) else { return }
        var records = memory.gitHandoffs
        records[index] = updated
        try saveHandoffs(records)
    }

    /// Only a fresh observation of both checkouts can commit an active
    /// checkpoint. This is independent of folder readiness and inactive refs.
    private func confirm(_ pair: GitHandoffPair.State, since record: GitHandoffRecord, token: Int) throws -> GitHandoffRecord {
        try pair.verifyIdentities(record)
        try validateSubmodules(pair.submodulePaths, of: record.handoff, access: record.access)
        var next = record
        next.baseline = try pair.common(allowPendingBranches: true)
        next.localIdentity = pair.local.identity
        next.remoteIdentity = pair.remote.identity
        next.agreedBranches = pair.agreements(since: record.agreedBranches)
        next.delivery = nil
        try replaceRecord(record, with: next, token: token)
        return next
    }

    private func transferActive(_ current: GitHandoffPair.State, fromMac: Bool, pair: GitHandoffPair,
                                record: GitHandoffRecord, token: Int, recovery: GitStageDelivery? = nil) async throws -> GitHandoffRecord {
        let source = fromMac ? current.local : current.remote
        let destination = fromMac ? current.remote : current.local
        let sender = fromMac ? pair.local : pair.remote
        let receiver = fromMac ? pair.remote : pair.local
        let delivery = GitStageDelivery(fromMac: fromMac, before: destination.git, staged: source.git)
        var pending = record
        pending.delivery = delivery
        let intended = pending
        let operation: GitHandoffPeer.Operation
        if let recovery { operation = .advance(delivery: recovery) }
        else if let delivery { operation = .stage(token: delivery.id) }
        else { operation = .normal }
        try await sender.transfer(source, to: receiver, expecting: destination,
                                  baseline: recovery == nil ? record.baseline : nil, operation: operation) {
            if recovery != nil {
                guard try await pair.read() == current else { throw GitHandoffWait() }
            }
            _ = try await self.verifyAccess(record, token: token, matching: pair.local.exclusions, submodules: current.submodulePaths)
            // Journal only at the apply boundary. A recovery consumes the app's
            // token before touching refs, even if the reply is subsequently lost.
            try await self.replaceRecord(record, with: intended, token: token)
        }
        return intended
    }

    func reconcile(_ record: GitHandoffRecord, allowTransfer: Bool, checked: GitHandoffPair.State? = nil,
                   observedAt: Date = .now, exclusions: [String] = [], token: Int? = nil, silent: Bool = false) async {
        let handoff = record.handoff
        let checkToken = token ?? (gitEpochs[handoff.id] ?? 0)
        let previous = gitChecks[handoff.id]
        var observed: GitHandoffPair.State?
        var verifiedAt = observedAt
        func report(_ phase: GitHandoffStatus.Phase, _ message: String, reviews: [GitBranchReview] = []) {
            gitChecks[handoff.id] = GitHandoffStatus(handoff: handoff, phase: phase, message: message,
                local: observed?.local.git.revision ?? previous?.local,
                remote: observed?.remote.git.revision ?? previous?.remote,
                checkedAt: phase == .checking ? nil : (phase == .ready || phase == .review ? verifiedAt : .now),
                reviews: reviews, submodules: observed?.submodulePaths ?? [])
            publish()
        }
        if checked == nil && !silent {
            report(.checking, "Checking saved files, branches, commits and staged changes on both devices…")
        }
        do {
            let rules = checked == nil ? try await verifyAccess(record, token: checkToken) : exclusions
            let pair = handoffPair(handoff, access: record.access, exclusions: rules)
            var current: GitHandoffPair.State
            if let checked { current = checked } else { current = try await pair.read() }
            observed = current
            try validateCheck(record, token: checkToken)
            try validateSubmodules(current.submodulePaths, of: handoff, access: record.access)
            let plan: GitHandoffPair.State.Plan
            do {
                plan = try current.plan(since: record, compareWithSender: true)
            } catch let error as ActionError where current.isActiveCheckoutConflict(since: record) {
                if let review = try await pair.checkoutReview(current, since: record) {
                    try validateCheck(record, token: checkToken)
                    gitRetryAfter[handoff.id] = nil
                    deferGitRetry(handoff)
                    report(.blocked, current.checkoutConflictMessage(for: review), reviews: [review])
                    return
                }
                throw error
            }
            if plan == .waiting { throw GitFileMismatch() }
            if !allowTransfer && plan != .ready {
                gitRetryAfter[handoff.id] = .now + 4
                report(.waiting, "Waiting for the next check to sync all local branches.")
                return
            }
            if silent && (plan != .ready || current.local.branches != current.remote.branches) {
                report(.checking, "Syncing saved files, branches, commits and staged changes…")
            }

            var progress = record
            if plan == .send || plan == .receive || plan == .compareCommit {
                let fromMac: Bool
                var recovery: GitStageDelivery?
                if plan == .compareCommit {
                    let review: GitBranchReview
                    do {
                        review = try await pair.commitReview(current)
                    } catch {
                        if let fallback = try await pair.checkoutReview(current, since: record) {
                            try validateCheck(record, token: checkToken)
                            gitRetryAfter[handoff.id] = nil
                            deferGitRetry(handoff)
                            report(.blocked, current.checkoutConflictMessage(for: fallback), reviews: [fallback])
                            return
                        }
                        throw error
                    }
                    fromMac = review.destination == .server
                    recovery = try await pair.confirmedDelivery(current, record: record, fromMac: fromMac)
                    try validateCheck(record, token: checkToken)
                    guard recovery != nil else {
                        gitRetryAfter[handoff.id] = nil
                        deferGitRetry(handoff)
                        report(.blocked, "The newer commit matches both staging areas. A soft reset can look the same. Review the update before advancing this branch.", reviews: [review])
                        return
                    }
                } else { fromMac = plan == .send }

                let source = fromMac ? current.local : current.remote
                progress = try await transferActive(current, fromMac: fromMac, pair: pair, record: record, token: checkToken, recovery: recovery)
                // Read the *actual* pair before asking whether the repo is still
                // quiet. A commit arriving here leaves the receipt intact.
                verifiedAt = .now
                current = try await pair.read()
                observed = current
                try current.verifyIdentities(progress)
                guard current.local.git == source.git, current.remote.git == source.git,
                      current.local.files == source.files, current.remote.files == source.files else {
                    // For a non-staging transfer (delivery == nil), apply already verified that receiver
                    // reached source.git. If only the sender moved ahead before confirmation, persist
                    // source.git as the new baseline so the next check fast-forwards instead of blocking.
                    let receiverState = fromMac ? current.remote : current.local
                    if progress.delivery == nil, receiverState.git == source.git {
                        var advanced = progress
                        advanced.baseline = source.git
                        if !source.git.revision.commit.isEmpty {
                            var agreed = advanced.agreedBranches ?? [:]
                            agreed[source.git.revision.branch] = source.git.revision.commit
                            advanced.agreedBranches = agreed
                        }
                        try? replaceRecord(progress, with: advanced, token: checkToken)
                    }
                    throw GitHandoffWait()
                }
            }
            let active = try confirm(current, since: progress, token: checkToken)
            let submodules = current.submodulePaths
            @Sendable func authorize() async throws {
                _ = try await self.verifyAccess(active, token: checkToken, matching: rules, submodules: submodules)
            }
            var reviews = [GitBranchReview]()
            if current.local.branches != current.remote.branches {
                let updates = try await pair.syncBranches(current, agreed: active.agreedBranches, authorize: authorize)
                reviews = updates.reviews
                if updates.hasUpdates {
                    verifiedAt = .now
                    let latest = try await pair.read()
                    observed = latest
                    try latest.verifyIdentities(active)
                    guard latest.local.git == current.local.git, latest.remote.git == current.remote.git,
                          latest.local.files == current.local.files, latest.remote.files == current.remote.files,
                          latest.local.branches == current.local.branches.merging(updates.receive, uniquingKeysWith: { _, new in new }),
                          latest.remote.branches == current.remote.branches.merging(updates.send, uniquingKeysWith: { _, new in new })
                    else { throw GitHandoffWait() }
                    current = latest
                }
            }
            if plan != .ready { try await authorize() }
            if reviews.isEmpty { _ = try current.common() }
            _ = try confirm(current, since: active, token: checkToken)
            gitFailures[handoff.id] = nil
            gitRetryAfter[handoff.id] = nil
            if let first = reviews.first {
                let subject = reviews.count == 1 ? "“\(first.name)” needs review." : "\(reviews.count) inactive branches need review."
                report(.review, "The active branch, staging and saved files matched. \(subject) Other branches keep syncing.", reviews: reviews)
            } else {
                report(.ready, current.readyMessage)
            }
        } catch {
            guard (gitEpochs[handoff.id] ?? 0) == checkToken else { return }
            let waiting = error is GitHandoffWait || error is GitFileMismatch || (error as? ActionError)?.retryable == true
            if waiting {
                gitFailures[handoff.id] = nil
                gitRetryAfter[handoff.id] = .now + 4
                if silent, error is GitHandoffWait,
                   let existing = gitChecks[handoff.id], existing.phase == .ready || existing.phase == .review {
                    return
                }
            } else {
                gitRetryAfter[handoff.id] = nil
                deferGitRetry(handoff)
            }
            report(waiting ? .waiting : .blocked, error is GitFileMismatch ? GitHandoffPair.State.filesDiffer : error.localizedDescription)
        }
    }

    public func resolveGitBranch(_ review: GitBranchReview, updating chosenDestination: GitBranchReview.Destination?, in handoff: GitHandoff) async throws {
        try await beginGitCheck(handoff)
        defer { gitBusy.remove(handoff.id) }
        let changed = ActionError("This branch changed since the preview. Check the repository and review the current tips.")
        guard let side = chosenDestination ?? review.destination, let last = gitChecks[handoff.id], last.reviews.contains(review),
              let record = memory.gitHandoffs.first(where: { $0.handoff == handoff }) else { throw changed }
        if review.kind != .checkout && chosenDestination != nil && chosenDestination != review.destination {
            throw changed
        }
        let checkToken = gitEpochs[handoff.id] ?? 0
        gitChecks[handoff.id] = GitHandoffStatus(handoff: handoff, phase: .checking, message: "Verifying the reviewed branch…",
                                                 local: last.local, remote: last.remote)
        publish()
        do {
            let rules = try await verifyAccess(record, token: checkToken)
            let pair = handoffPair(handoff, access: record.access, exclusions: rules)
            let current = try await pair.read()
            let fromMac = side == .server
            let source = fromMac ? current.local : current.remote
            let destination = fromMac ? current.remote : current.local
            let sender = fromMac ? pair.local : pair.remote
            let receiver = fromMac ? pair.remote : pair.local
            let operation: GitHandoffPeer.Operation
            let updates: [String: String]?
            switch review.kind {
            case .commit:
                let plan = try current.plan(since: record)
                guard plan == .compareCommit, try await pair.commitReview(current) == review else { throw changed }
                operation = .advance(delivery: nil)
                updates = nil
            case .divergent:
                let plan = try current.plan(since: record)
                guard plan == .branches, let old = destination.branches[review.name], let new = source.branches[review.name],
                      record.agreedBranches?[review.name] == old,
                      try await pair.branchPlan(current, agreed: record.agreedBranches).reviews.contains(review) else { throw changed }
                operation = .replaceInactive(previous: old)
                updates = [review.name: new]
            case .checkout:
                guard current.isActiveCheckoutConflict(since: record),
                      current.local.identity == review.localIdentity,
                      current.remote.identity == review.remoteIdentity,
                      current.local.git == review.checkpoint,
                      current.remote.git == review.remoteCheckpoint,
                      current.local.files == review.files,
                      current.remote.files == review.remoteFiles else { throw changed }
                operation = .replaceActive(expected: destination.git)
                updates = nil
            case .collision, .occupied, .rewound: throw changed
            }
            _ = try await verifyAccess(record, token: checkToken, matching: rules, submodules: current.submodulePaths)
            var cleared = record
            cleared.delivery = nil
            let next = cleared
            try await sender.transfer(source, to: receiver, expecting: destination, branchUpdates: updates,
                                      operation: operation, knownBaseCommit: record.baseline.revision.commit) {
                guard try await pair.read() == current else { throw changed }
                _ = try await self.verifyAccess(record, token: checkToken, matching: rules, submodules: current.submodulePaths)
                try await self.replaceRecord(record, with: next, token: checkToken)
            }
            try validateCheck(next, token: checkToken)
            var reconciledRecord = next
            if review.kind == .checkout {
                reconciledRecord.baseline = source.git
                if !source.git.revision.commit.isEmpty {
                    var agreed = reconciledRecord.agreedBranches ?? [:]
                    agreed[source.git.revision.branch] = source.git.revision.commit
                    reconciledRecord.agreedBranches = agreed
                }
                try replaceRecord(next, with: reconciledRecord, token: checkToken)
            }
            await reconcile(reconciledRecord, allowTransfer: true, token: checkToken)
        } catch {
            if (gitEpochs[handoff.id] ?? 0) == checkToken && gitChecks[handoff.id]?.phase == .checking {
                let keepReviews = error is GitFileMismatch || error is GitHandoffWait
                gitChecks[handoff.id] = GitHandoffStatus(handoff: handoff, phase: .blocked, message: error.localizedDescription,
                                                         local: last.local, remote: last.remote, checkedAt: .now,
                                                         reviews: keepReviews ? last.reviews : [])
                publish()
            }
            throw error
        }
    }

    static let gitReadyFreshness: TimeInterval = 120

    private func canKeepHandoffReady(_ record: GitHandoffRecord, in snapshot: SyncSnapshot) -> Bool {
        let handoff = record.handoff
        guard phase == .running,
              pauseChanges == 0,
              memory.pause?.devices.contains(handoff.serverID) != true,
              let folder = snapshot.folder(handoff.folderID), !folder.isPaused,
              folder.failedItems == 0,
              snapshot.server(handoff.serverID)?.isConnected == true,
              memory.sshTargets[handoff.serverID] == record.access.target else { return false }
        switch folder.state {
        case .failed, .paused, .unknown, .outOfDate:
            return false
        case .upToDate, .scanning, .waiting, .preparing, .syncing, .cleaning:
            break
        }
        // Only invalidate this repository if an active download overlaps its path or a shared #include file.
        if let active = state.downloads[handoff.folderID], !active.isEmpty {
            let includes = gitIncludeFiles[handoff.folderID] ?? []
            if active.keys.contains(where: { path in
                GitPathScope.overlaps(handoff.path, with: path)
                    || includes.contains(where: { GitPathScope.overlaps($0, with: path) })
            }) {
                return false
            }
        }
        return true
    }

    func handoffStatuses(in snapshot: SyncSnapshot, now: Date) -> [GitHandoffStatus] {
        memory.gitHandoffs.map { record in
            let handoff = record.handoff
            let status = gitChecks[handoff.id]
            if let status, status.phase != .ready && status.phase != .review { return status }
            if let status, let checked = status.checkedAt, now.timeIntervalSince(checked) < Self.gitReadyFreshness,
               canKeepHandoffReady(record, in: snapshot) {
                do { try validateSubmodules(status.submodules, of: handoff, access: record.access, now: now) }
                catch {
                    return GitHandoffStatus(handoff: handoff, phase: .waiting, message: error.localizedDescription,
                                            local: status.local, remote: status.remote, checkedAt: checked)
                }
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
