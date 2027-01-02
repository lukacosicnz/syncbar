import Foundation
import ServerSetup
import SyncthingKit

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
            gitAutomation[handoff.folderID]?.unindexed.remove(handoff.path)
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
            gitAutomation[handoff.folderID]?.unindexed.remove(handoff.path)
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

    public func setGitAutoMerge(_ handoff: GitHandoff, enabled: Bool) async throws {
        try await beginGitCheck(handoff)
        defer { gitBusy.remove(handoff.id) }
        var records = memory.gitHandoffs
        guard let index = records.firstIndex(where: { $0.handoff == handoff }) else {
            throw ActionError("Git Handoff is off for this repository.")
        }
        records[index].autoMergeDisabled = enabled ? nil : true
        if !enabled { records[index].pendingMerge = nil }
        try saveHandoffs(records)
        gitChecks[handoff.id] = nil
        gitFailures[handoff.id] = nil
        gitRetryAfter[handoff.id] = nil
        publish()
        wakeGitHandoffs()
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
        next.pendingMerge = nil
        try replaceRecord(record, with: next, token: token)
        return next
    }

    private func transferActive(_ current: GitHandoffPair.State, fromMac: Bool, pair: GitHandoffPair,
                                record: GitHandoffRecord, token: Int, recovery: GitStageDelivery? = nil,
                                advanceOnly: Bool = false) async throws -> GitHandoffRecord {
        let source = fromMac ? current.local : current.remote
        let destination = fromMac ? current.remote : current.local
        let sender = fromMac ? pair.local : pair.remote
        let receiver = fromMac ? pair.remote : pair.local
        let delivery = recovery == nil ? GitStageDelivery(fromMac: fromMac, before: destination.git, staged: source.git) : nil
        var pending = record
        pending.delivery = delivery
        pending.pendingMerge = nil
        let intended = pending
        let operation: GitHandoffPeer.Operation
        if let recovery { operation = advanceOnly ? .advance(delivery: recovery) : .recover(delivery: recovery) }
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

    private func mergeActive(_ current: GitHandoffPair.State, pair: GitHandoffPair,
                             record: GitHandoffRecord, token: Int, after wait: GitMergeWait?) async throws -> GitHandoffRecord? {
        @Sendable func authorize(_ expected: GitHandoffRecord) async throws {
            _ = try await self.verifyAccess(expected, token: token, matching: pair.local.exclusions)
        }
        guard let pending = try await pair.prepareMerge(current, since: record, after: wait, authorize: {
            try await authorize(record)
        }) else { return nil }

        var journal = record
        journal.pendingMerge = pending
        var server = current.remote
        if server.git != pending.result.git {
            guard try await pair.read() == current else { throw GitHandoffWait() }
            try await authorize(record)
            try replaceRecord(record, with: journal, token: token)
            server = try await pair.remote.applyMerge(pending.result, to: server)
        }
        // The machines can't share one ref transaction. Recheck both before
        // the second write, including after resuming a journaled first write.
        let halfway = GitHandoffPair.State(local: current.local, remote: server)
        guard try await pair.read() == halfway else { throw GitHandoffWait() }
        try await authorize(journal)
        _ = try await pair.local.applyMerge(pending.result, to: current.local, stamp: pending.localStamp)
        return journal
    }

    func reconcile(_ record: GitHandoffRecord, allowTransfer: Bool, checked: GitHandoffPair.State? = nil,
                   observedAt: Date = .now, exclusions: [String] = [], token: Int? = nil, silent: Bool = false) async {
        let handoff = record.handoff
        let checkToken = token ?? (gitEpochs[handoff.id] ?? 0)
        let previous = gitChecks[handoff.id]
        var observed: GitHandoffPair.State?
        var activePair: GitHandoffPair?
        var transferFromMac: Bool?
        var verifiedAt = observedAt
        func report(_ phase: GitHandoffStatus.Phase, _ message: String, reviews: [GitBranchReview] = [],
                    mergeWait: GitMergeWait? = nil) {
            gitChecks[handoff.id] = GitHandoffStatus(handoff: handoff, phase: phase, message: message,
                local: observed?.local.git.revision ?? previous?.local,
                remote: observed?.remote.git.revision ?? previous?.remote,
                checkedAt: phase == .checking ? nil : (phase == .ready || phase == .review ? verifiedAt : .now),
                reviews: reviews, mergeWait: mergeWait, submodules: observed?.submodulePaths ?? [])
            publish()
        }
        if checked == nil && !silent && previous?.mergeWait == nil {
            report(.checking, "Checking saved files, branches, commits and staged changes on both devices…")
        }
        do {
            let rules = checked == nil ? try await verifyAccess(record, token: checkToken) : exclusions
            let pair = handoffPair(handoff, access: record.access, exclusions: rules)
            activePair = pair
            var current: GitHandoffPair.State
            if let checked { current = checked } else { current = try await pair.read() }
            observed = current
            try validateCheck(record, token: checkToken)
            try validateSubmodules(current.submodulePaths, of: handoff, access: record.access)
            func reviewCheckout(_ state: GitHandoffPair.State, elapsed: GitMergeWait? = nil) async throws {
                guard let review = try await pair.checkoutReview(state, since: record) else { throw GitHandoffWait() }
                try validateCheck(record, token: checkToken)
                gitRetryAfter[handoff.id] = nil
                deferGitRetry(handoff)
                // Keep an unresolved merge in review on subsequent checks. A
                // changed candidate still has to complete its own quiet period.
                report(.blocked, state.checkoutConflictMessage(for: review), reviews: [review], mergeWait: elapsed)
            }
            let plan: GitHandoffPair.State.Plan
            do {
                plan = try current.plan(since: record, compareWithSender: true)
            } catch is ActionError where current.isActiveCheckoutConflict(since: record) {
                try current.verifyIdentities(record)
                try await reviewCheckout(current)
                return
            }
            if plan == .waiting { throw GitFileMismatch() }
            if !allowTransfer && plan != .ready {
                gitRetryAfter[handoff.id] = .now + 4
                report(.waiting, "Waiting for the next check to sync all local branches.")
                return
            }
            if silent && (plan == .send || plan == .receive || plan == .compareCommit || plan == .recoverDelivery) {
                report(.checking, "Syncing saved files, branches, commits and staged changes…")
            }

            var progress = record
            if plan == .tryMerge {
                let wait = previous?.mergeWait
                if wait.map({ $0.deadline <= .now }) ?? true {
                    report(.checking, "Checking whether both commits can merge without changing saved files…")
                }
                guard let journal = try await mergeActive(current, pair: pair, record: record, token: checkToken,
                                                          after: wait) else {
                    let elapsed = wait.flatMap { $0.deadline <= .now && $0.matches(current) ? $0 : nil }
                    try await reviewCheckout(current, elapsed: elapsed)
                    return
                }
                progress = journal
                verifiedAt = .now
                current = try await pair.read()
                observed = current
                guard let pending = journal.pendingMerge, current.local.git == pending.result.git,
                      current.remote.git == pending.result.git, current.local.files == pending.files,
                      current.remote.files == pending.files else { throw GitHandoffWait() }
            } else if plan == .send || plan == .receive || plan == .compareCommit || plan == .recoverDelivery {
                let fromMac: Bool
                var recovery: GitStageDelivery?
                var advanceOnly = false
                if plan == .compareCommit {
                    let review: GitBranchReview?
                    do {
                        review = try await pair.commitReview(current)
                    } catch {
                        review = nil
                    }
                    if let review {
                        fromMac = review.destination == .server
                        recovery = try await pair.confirmedDelivery(current, record: record, fromMac: fromMac, requireMatchingIndex: true)
                        try validateCheck(record, token: checkToken)
                        if recovery != nil {
                            advanceOnly = true
                        } else {
                            gitRetryAfter[handoff.id] = nil
                            deferGitRetry(handoff)
                            report(.blocked, "The newer commit matches both staging areas. A soft reset can look the same. Review the update before advancing this branch.", reviews: [review])
                            return
                        }
                    } else if let delivery = record.delivery,
                              let verified = try await pair.confirmedDelivery(current, record: record, fromMac: delivery.fromMac, requireMatchingIndex: false) {
                        try validateCheck(record, token: checkToken)
                        fromMac = delivery.fromMac
                        recovery = verified
                    } else {
                        try await reviewCheckout(current)
                        return
                    }
                } else if plan == .recoverDelivery {
                    guard let delivery = record.delivery else { throw GitHandoffWait() }
                    fromMac = delivery.fromMac
                    recovery = try await pair.confirmedDelivery(current, record: record, fromMac: fromMac, requireMatchingIndex: false)
                    try validateCheck(record, token: checkToken)
                    guard recovery != nil else {
                        if current.isActiveCheckoutConflict(since: record) {
                            try await reviewCheckout(current)
                        } else {
                            gitRetryAfter[handoff.id] = nil
                            deferGitRetry(handoff)
                            report(.blocked, "The staging areas differ on “\(current.local.git.revision.branch)”. Compare git diff --cached on both devices before continuing.")
                        }
                        return
                    }
                } else { fromMac = plan == .send }
                transferFromMac = fromMac

                let source = fromMac ? current.local : current.remote
                progress = try await transferActive(current, fromMac: fromMac, pair: pair, record: record, token: checkToken, recovery: recovery, advanceOnly: advanceOnly)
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
            var active = try confirm(current, since: progress, token: checkToken)
            let submodules = current.submodulePaths
            @Sendable func authorize(_ expected: GitHandoffRecord) async throws {
                _ = try await self.verifyAccess(expected, token: checkToken, matching: rules, submodules: submodules)
            }
            var reviews = [GitBranchReview]()
            if current.local.branches != current.remote.branches {
                let currentRecord = active
                let updates = try await pair.syncBranches(current, agreed: active.agreedBranches) {
                    try await authorize(currentRecord)
                }
                reviews = updates.reviews
                if updates.hasUpdates {
                    let deletedNames = Set(updates.deleteLocal.keys).union(updates.deleteRemote.keys)
                    if !deletedNames.isEmpty {
                        var cleaned = active
                        for name in deletedNames { cleaned.agreedBranches?.removeValue(forKey: name) }
                        if cleaned != active {
                            try? replaceRecord(active, with: cleaned, token: checkToken)
                            active = cleaned
                        }
                    }
                    verifiedAt = .now
                    let latest = try await pair.read()
                    observed = latest
                    try latest.verifyIdentities(active)
                    var expectedLocal = current.local.branches.merging(updates.receive, uniquingKeysWith: { _, new in new })
                    for name in updates.deleteLocal.keys { expectedLocal.removeValue(forKey: name) }
                    var expectedRemote = current.remote.branches.merging(updates.send, uniquingKeysWith: { _, new in new })
                    for name in updates.deleteRemote.keys { expectedRemote.removeValue(forKey: name) }
                    guard latest.local.git == current.local.git, latest.remote.git == current.remote.git,
                          latest.local.files == current.local.files, latest.remote.files == current.remote.files,
                          latest.local.branches == expectedLocal,
                          latest.remote.branches == expectedRemote
                    else { throw GitHandoffWait() }
                    current = latest
                }
            }
            if plan != .ready { try await authorize(active) }
            if reviews.isEmpty { _ = try current.common() }
            _ = try confirm(current, since: active, token: checkToken)
            gitFailures[handoff.id] = nil
            gitRetryAfter[handoff.id] = nil
            if let first = reviews.first {
                let subject = reviews.count == 1 ? "“\(first.name)” needs review." : "\(reviews.count) inactive branches need review."
                report(.review, "The active branch, staging and saved files matched. \(subject) Other branches keep syncing.", reviews: reviews)
            } else {
                let message = plan == .tryMerge ? "SyncBar merged both commits without changing saved files. " : ""
                report(.ready, message + current.readyMessage)
            }
        } catch {
            guard !Task.isCancelled, !isQuitting, phase == .running,
                  memory.gitHandoffs.contains(where: { $0.handoff == handoff }),
                  (gitEpochs[handoff.id] ?? 0) == checkToken else { return }
            if let wait = error as? GitMergeWait {
                let seconds = max(1, ContinuousClock.now.duration(to: wait.deadline).components.seconds + 1)
                let remaining = seconds < 60 ? "less than a minute" : "about \((seconds + 59) / 60) min"
                gitFailures[handoff.id] = nil
                gitRetryAfter[handoff.id] = .now + min(20, TimeInterval(seconds))
                report(.waiting, "Both devices committed changes. SyncBar will check for a safe merge in \(remaining). New changes restart the five-minute wait.", mergeWait: wait)
                return
            }
            if error.isServerUnreachable {
                noteUnreachable(handoff, because: error)
                publish()
                return
            }
            let waiting = error is GitHandoffWait || error is GitFileMismatch || (error as? ActionError)?.retryable == true
            if waiting {
                gitFailures[handoff.id] = nil
                if silent, error is GitHandoffWait,
                   let existing = gitChecks[handoff.id],
                   existing.phase == .ready || existing.phase == .review || existing.phase == .blocked {
                    gitRetryAfter[handoff.id] = .now + 4
                    return
                }
            } else {
                gitRetryAfter[handoff.id] = nil
                deferGitRetry(handoff)
            }
            var message = error.localizedDescription
            if let mismatch = error as? GitFileMismatch {
                // On silent background polls, wait until the mismatch persists across a retry
                // before running the full two-peer file digest comparison.
                if let activePair, !silent || previous?.phase == .waiting {
                    let serverName = makeSnapshot().server(handoff.serverID)?.name ?? "the server"
                    let receiverListing: (Bool, String, String?)? = if let fromMac = transferFromMac, let listing = mismatch.listing {
                        (fromMac, listing, mismatch.intent)
                    } else {
                        nil
                    }
                    message = await activePair.diagnoseFileMismatch(serverName: serverName, receiverListing: receiverListing)
                    guard !Task.isCancelled, !isQuitting, phase == .running,
                          memory.gitHandoffs.contains(where: { $0.handoff == handoff }),
                          (gitEpochs[handoff.id] ?? 0) == checkToken else { return }
                } else {
                    message = GitHandoffPair.State.filesDiffer
                }
            }
            if waiting { gitRetryAfter[handoff.id] = .now + 4 }
            report(waiting ? .waiting : .blocked, message)
        }
    }

    public func resolveGitBranch(_ review: GitBranchReview, updating chosenDestination: GitBranchReview.Destination?,
                                 worktree: GitWorktreeResolution = .none, in handoff: GitHandoff) async throws {
        try await beginGitCheck(handoff)
        defer { gitBusy.remove(handoff.id) }
        let changed = ActionError("This branch changed since the preview. Check the repository and review the current tips.")
        guard let side = chosenDestination ?? review.destination, let last = gitChecks[handoff.id], last.reviews.contains(review),
              let record = memory.gitHandoffs.first(where: { $0.handoff == handoff }) else { throw changed }
        let canDirect = review.canUpdateDirectly(on: side)
        let canDetach = review.canDetachWorktree(on: side)
        let canRemove = review.canRemoveWorktree(on: side)
        switch review.kind {
        case .commit:
            guard worktree == .none else { throw changed }
            if let chosenDestination, chosenDestination != review.destination { throw changed }
        case .divergent:
            if let dest = review.destination {
                if let chosenDestination, chosenDestination != dest { throw changed }
            }
            switch worktree {
            case .none: guard canDirect else { throw changed }
            case .detach: guard canDetach else { throw changed }
            case .remove: throw changed
            }
        case .rewound:
            switch worktree {
            case .none: guard canDirect else { throw changed }
            case .detach: guard canDetach else { throw changed }
            case .remove: throw changed
            }
        case .deleted:
            guard let survivor = review.destination else { throw changed }
            switch worktree {
            case .none: guard canDirect else { throw changed }
            case .detach: guard side == survivor && canDetach else { throw changed }
            case .remove: guard side == survivor && canRemove else { throw changed }
            }
        case .occupied:
            guard worktree == .detach, review.destination == side, canDetach else { throw changed }
        case .checkout:
            guard worktree == .none else { throw changed }
        case .collision:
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
            var detachWorktrees: [String: String]? = nil
            switch review.kind {
            case .commit:
                let plan = try current.plan(since: record)
                guard plan == .compareCommit, try await pair.commitReview(current) == review else { throw changed }
                operation = .advance(delivery: nil)
                updates = nil
            case .divergent:
                let plan = try current.plan(since: record)
                guard plan == .branches, let old = destination.branches[review.name], let new = source.branches[review.name],
                      current.local.branches[review.name] == review.localTip,
                      current.remote.branches[review.name] == review.remoteTip,
                      review.destination == nil || record.agreedBranches?[review.name] == old,
                      try await pair.branchPlan(current, agreed: record.agreedBranches).reviews.contains(review) else { throw changed }
                if worktree == .detach {
                    guard let wtPath = review.worktree(on: side)?.path else { throw changed }
                    detachWorktrees = [review.name: wtPath]
                }
                operation = .replaceInactive(previous: old)
                updates = [review.name: new]
            case .rewound:
                let plan = try current.plan(since: record)
                guard plan == .branches, let old = destination.branches[review.name], let new = source.branches[review.name],
                      current.local.branches[review.name] == review.localTip,
                      current.remote.branches[review.name] == review.remoteTip,
                      try await pair.branchPlan(current, agreed: record.agreedBranches).reviews.contains(review) else { throw changed }
                if worktree == .detach {
                    guard let wtPath = review.worktree(on: side)?.path else { throw changed }
                    detachWorktrees = [review.name: wtPath]
                }
                operation = .replaceInactive(previous: old)
                updates = [review.name: new]
            case .occupied:
                let plan = try current.plan(since: record)
                guard plan == .branches, let new = source.branches[review.name],
                      destination.branches[review.name] != nil,
                      current.local.branches[review.name] == review.localTip,
                      current.remote.branches[review.name] == review.remoteTip,
                      let wtPath = review.worktree(on: side)?.path,
                      try await pair.branchPlan(current, agreed: record.agreedBranches).reviews.contains(review) else { throw changed }
                detachWorktrees = [review.name: wtPath]
                operation = .normal
                updates = [review.name: new]
            case .deleted:
                let plan = try current.plan(since: record)
                guard plan == .branches, let survivor = review.destination,
                      current.local.branches[review.name] == review.localTip,
                      current.remote.branches[review.name] == review.remoteTip,
                      try await pair.branchPlan(current, agreed: record.agreedBranches).reviews.contains(review) else { throw changed }
                if side == survivor {
                    let survivingState = survivor == .mac ? current.local : current.remote
                    let missingState = survivor == .mac ? current.remote : current.local
                    let survivingPeer = survivor == .mac ? pair.local : pair.remote
                    guard let old = survivingState.branches[review.name], missingState.branches[review.name] == nil else { throw changed }
                    let wtPath = worktree == .none ? nil : review.worktree(on: survivor)?.path
                    if worktree != .none, wtPath == nil { throw changed }
                    _ = try await verifyAccess(record, token: checkToken, matching: rules, submodules: current.submodulePaths)
                    var cleared = record
                    cleared.delivery = nil
                    let next = cleared
                    try await survivingPeer.deleteBranch(survivingState, incoming: missingState, name: review.name, tip: old,
                                                         worktreeResolution: worktree, worktreePath: wtPath) {
                        guard try await pair.read() == current else { throw changed }
                        _ = try await self.verifyAccess(record, token: checkToken, matching: rules, submodules: current.submodulePaths)
                        try await self.replaceRecord(record, with: next, token: checkToken)
                    }
                    // Immediately forget the deleted branch from agreedBranches so a
                    // recreated branch cannot be mistaken for a pending deletion if
                    // validateCheck or reconcile exits early.
                    var cleaned = next
                    cleaned.agreedBranches?.removeValue(forKey: review.name)
                    if let idx = memory.gitHandoffs.firstIndex(of: next) {
                        var records = memory.gitHandoffs
                        records[idx] = cleaned
                        try? saveHandoffs(records)
                    }
                    try validateCheck(cleaned, token: checkToken)
                    await reconcile(cleaned, allowTransfer: true, token: checkToken)
                    return
                }
                guard let tip = source.branches[review.name], destination.branches[review.name] == nil else { throw changed }
                operation = .normal
                updates = [review.name: tip]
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
            case .collision: throw changed
            }
            _ = try await verifyAccess(record, token: checkToken, matching: rules, submodules: current.submodulePaths)
            var cleared = record
            cleared.delivery = nil
            cleared.pendingMerge = nil
            let next = cleared
            try await sender.transfer(source, to: receiver, expecting: destination, branchUpdates: updates,
                                      detachWorktrees: detachWorktrees,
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
                if error.isServerUnreachable {
                    noteUnreachable(handoff, because: error)
                } else {
                    let keepReviews = error is GitFileMismatch || error is GitHandoffWait
                    gitChecks[handoff.id] = GitHandoffStatus(handoff: handoff, phase: .blocked, message: error.localizedDescription,
                                                             local: last.local, remote: last.remote, checkedAt: .now,
                                                             reviews: keepReviews ? last.reviews : [])
                }
                publish()
            }
            throw error
        }
    }

    /// Without the server there is no telling how a repository is, so whatever was known has to be checked again.
    func noteUnreachable(_ handoff: GitHandoff, because error: any Error) {
        let last = gitChecks[handoff.id]
        gitFailures[handoff.id] = nil
        gitRetryAfter[handoff.id] = .now + 30
        gitChecks[handoff.id] = GitHandoffStatus(handoff: handoff, phase: .waiting, message: error.localizedDescription,
                                                 local: last?.local, remote: last?.remote, checkedAt: last?.checkedAt, isUnreachable: true)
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
            var status = handoffStatus(record, in: snapshot, now: now)
            status.autoMerge = record.autoMerge
            return status
        }
    }

    private func handoffStatus(_ record: GitHandoffRecord, in snapshot: SyncSnapshot, now: Date) -> GitHandoffStatus {
        let handoff = record.handoff
        let status = gitChecks[handoff.id]
        // Nothing can be checked or resolved until the server is back. Problems found earlier are kept for then.
        if let server = snapshot.server(handoff.serverID), !server.isPaused, !server.isConnected || phase != .running {
            return GitHandoffStatus(handoff: handoff, phase: .waiting,
                message: "Waiting for \(server.name). SyncBar checks this repository again once it’s connected.",
                local: status?.local, remote: status?.remote, checkedAt: status?.checkedAt, isUnreachable: true)
        }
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

extension Error {
    /// The server went away before or during a check. That isn't a problem with any repository.
    var isServerUnreachable: Bool {
        switch self {
        case let error as ActionError: error.isConnectionLoss
        case let error as ServerSetupError: error.isConnectionLoss
        case let error as SyncthingError:
            switch error {
            case .notRunning, .timedOut, .transport: true
            default: false
            }
        default: false
        }
    }
}

struct GitHandoffWait: LocalizedError, Sendable {
    var errorDescription: String? { "Wait for this folder to finish syncing on both devices." }
}
