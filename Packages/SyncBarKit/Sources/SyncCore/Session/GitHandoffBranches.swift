import Foundation

/// Kept in the live status, so a pause, restart or Syncthing disk event
/// invalidates the timer. File stamps catch rewrites of identical bytes.
struct GitMergeWait: Error, Equatable, Sendable {
    let local: GitCheckpoint
    let remote: GitCheckpoint
    let files: String
    let localFiles: String
    let remoteFiles: String
    var deadline: ContinuousClock.Instant

    func matches(_ state: GitHandoffPair.State) -> Bool {
        local == state.local.git && remote == state.remote.git && files == state.local.files && files == state.remote.files
    }

    static func check(_ state: GitHandoffPair.State, localFiles: String, remoteFiles: String,
                      previous: Self?, now: ContinuousClock.Instant = .now) throws {
        if let previous, previous.matches(state), previous.localFiles == localFiles, previous.remoteFiles == remoteFiles {
            if now < previous.deadline { throw previous }
            return
        }
        throw Self(local: state.local.git, remote: state.remote.git, files: state.local.files,
                   localFiles: localFiles, remoteFiles: remoteFiles, deadline: now + .seconds(300))
    }
}

extension GitHandoffPair.State {
    /// Keep a prior tip while the branch still exists on both sides, or while it is
    /// absent on one side and unchanged on the surviving side (pending deletion review).
    func agreements(since previous: [String: String]? = nil) -> [String: String] {
        var result = [String: String]()
        for name in Set(local.branches.keys).union(remote.branches.keys) {
            let here = local.branches[name], there = remote.branches[name]
            if let here, let there {
                result[name] = here == there ? here : previous?[name]
            } else if let prev = previous?[name], here == prev || there == prev {
                result[name] = prev
            }
        }
        return result
    }

    func review(_ name: String, _ kind: GitBranchReview.Kind, updating destination: GitBranchReview.Destination? = nil,
                localOccupiedWorktree: String? = nil, remoteOccupiedWorktree: String? = nil,
                localWorktree: GitOccupiedWorktree? = nil, remoteWorktree: GitOccupiedWorktree? = nil,
                mergeStatus: GitBranchMergeStatus = .unmerged,
                canUpdateMac: Bool = true, canUpdateServer: Bool = true) -> GitBranchReview {
        GitBranchReview(name: name, kind: kind, localTip: local.branches[name], remoteTip: remote.branches[name],
                        destination: destination,
                        localOccupiedWorktree: localOccupiedWorktree ?? localWorktree?.path,
                        remoteOccupiedWorktree: remoteOccupiedWorktree ?? remoteWorktree?.path,
                        localWorktree: localWorktree, remoteWorktree: remoteWorktree,
                        mergeStatus: mergeStatus,
                        canUpdateMac: canUpdateMac, canUpdateServer: canUpdateServer,
                        localIdentity: local.identity, remoteIdentity: remote.identity,
                        checkpoint: local.git, files: local.files)
    }

    func isActiveCheckoutConflict(since record: GitHandoffRecord) -> Bool {
        guard local.git != remote.git, local.git != record.baseline, remote.git != record.baseline else { return false }
        guard !local.git.revision.commit.isEmpty, !remote.git.revision.commit.isEmpty else { return false }
        return local.files == remote.files || local.git.index != remote.git.index
    }

    func checkoutConflictMessage(for review: GitBranchReview) -> String {
        let a = local.git.revision, b = remote.git.revision
        if a.branch != b.branch {
            return "Both checkouts moved to different branches (“\(a.branch)” and “\(b.branch)”). Choose which copy to keep below."
        }
        if a.commit == b.commit {
            return "The staging areas differ on “\(a.branch)”. Choose which device’s staging to keep below, or compare git diff --cached in Git."
        }
        switch review.destination {
        case .mac:
            return "The server is ahead on “\(a.branch)”, and both copies moved since the last SyncBar checkpoint. Review both tips below to update This Mac or keep This Mac’s copy."
        case .server:
            return "This Mac is ahead on “\(a.branch)”, and both copies moved since the last SyncBar checkpoint. Review both tips below to update the server or keep the server’s copy."
        case nil:
            return "Both devices changed on “\(a.branch)”. Choose which copy to keep below, or reconcile them in Git."
        }
    }
}

extension GitHandoffPair {
    /// Validate and exchange only committed objects. A nil result means there
    /// is no safe automatic merge and the usual checkout review still applies.
    func prepareMerge(_ state: State, since record: GitHandoffRecord, after wait: GitMergeWait? = nil,
                      authorize: @Sendable () async throws -> Void) async throws -> GitPendingMerge? {
        guard try state.plan(since: record) == .tryMerge else { return nil }
        let a = state.local, b = state.remote, base = record.baseline.revision.commit
        async let here = local.mergeCheck(a, other: b, base: base)
        async let there = remote.mergeCheck(b, other: a, base: base)
        let (left, right) = try await (here, there)
        if let pending = record.pendingMerge, pending.result.git == b.git, pending.before == a.git,
           pending.files == a.files, let stamp = pending.localStamp, left.ok == true, stamp == left.stamp {
            // The Mac's prepared objects were unreachable during the interruption.
            if left.have?.contains(b.git.revision.commit) != true {
                try await authorize()
                try await remote.copyMergeTip(b, to: local, expecting: a, base: base)
            }
            return pending
        }
        guard left.ok == true, right.ok == true,
              let localFiles = left.fingerprint, let remoteFiles = right.fingerprint else { return nil }
        try GitMergeWait.check(state, localFiles: localFiles, remoteFiles: remoteFiles, previous: wait)

        let macTip = a.git.revision.commit, serverTip = b.git.revision.commit
        if left.have?.contains(serverTip) != true {
            try await authorize()
            try await remote.copyMergeTip(b, to: local, expecting: a, base: base)
        }
        if right.have?.contains(macTip) != true {
            try await authorize()
            try await local.copyMergeTip(a, to: remote, expecting: b, base: base)
        }
        try await authorize()
        let parents = [macTip, serverTip], time = Int64(Date.now.timeIntervalSince1970)
        async let mac = local.prepareMerge(a, other: b, base: base, parents: parents, time: time)
        async let server = remote.prepareMerge(b, other: a, base: base, parents: parents, time: time)
        let (first, second) = try await (mac, server)
        guard let first, first == second, first.git.revision.branch == a.git.revision.branch else { return nil }
        return GitPendingMerge(before: a.git, files: a.files, localStamp: left.stamp, result: first)
    }

    /// Equal staging and files alone also describe a deliberate soft reset.
    /// Establish the direction in Git first. Automatic approval additionally
    /// requires a live receipt for this exact delivery on the receiving peer.
    func commitReview(_ state: State) async throws -> GitBranchReview {
        let a = state.local, b = state.remote
        let branch = a.git.revision.branch
        async let here = local.committedIndex(a, parent: b.git.revision.commit)
        async let there = remote.committedIndex(b, parent: a.git.revision.commit)
        let (send, receive) = try await (here, there)
        guard send != receive else {
            throw ActionError("“\(branch)” has different commits on both devices. The staging areas match, but neither commit directly records the other side’s staged work. Compare git log on both devices and reconcile the branch in Git.")
        }
        return state.review(branch, .commit, updating: send ? .server : .mac)
    }

    func checkoutReview(_ state: State, since record: GitHandoffRecord) async throws -> GitBranchReview? {
        guard state.isActiveCheckoutConflict(since: record) else { return nil }
        let a = state.local, b = state.remote
        let sameBranch = a.git.revision.branch == b.git.revision.branch
        var recommended: GitBranchReview.Destination?
        if sameBranch, a.git.revision.commit != b.git.revision.commit {
            async let here = local.compare(a, with: b)
            async let there = remote.compare(b, with: a)
            if let (left, right) = try? await (here, there) {
                let branch = a.git.revision.branch
                let macAhead = left.ahead.contains(branch)
                let serverAhead = right.ahead.contains(branch)
                if serverAhead && !macAhead { recommended = .mac }
                else if macAhead && !serverAhead { recommended = .server }
            }
        }
        return GitBranchReview(
            name: sameBranch ? a.git.revision.branch : "\(a.git.revision.branch) / \(b.git.revision.branch)",
            kind: .checkout,
            localTip: a.git.revision.commit,
            remoteTip: b.git.revision.commit,
            destination: recommended,
            localBranch: a.git.revision.branch,
            remoteBranch: b.git.revision.branch,
            localIdentity: a.identity,
            remoteIdentity: b.identity,
            checkpoint: a.git,
            remoteCheckpoint: b.git,
            files: a.files,
            remoteFiles: b.files
        )
    }

    func confirmedDelivery(_ state: State, record: GitHandoffRecord, fromMac: Bool,
                           requireMatchingIndex: Bool = true) async throws -> GitStageDelivery? {
        let source = fromMac ? state.local : state.remote
        let destination = fromMac ? state.remote : state.local
        let branch = destination.git.revision.branch
        guard let delivery = record.delivery, delivery.fromMac == fromMac, delivery.before == record.baseline,
              delivery.staged == destination.git, delivery.before.revision == destination.git.revision,
              source.git.revision.branch == branch, !source.git.revision.commit.isEmpty else { return nil }
        if requireMatchingIndex {
            guard delivery.staged.index == source.git.index, source.files == destination.files else { return nil }
        } else if source.git.revision.commit != destination.git.revision.commit {
            let comparison = try await (fromMac ? local : remote).compare(source, with: destination)
            guard comparison.ahead.contains(branch) else { return nil }
        }
        guard try await (fromMac ? remote : local).confirms(delivery, at: destination, from: source,
                                                            requireMatchingIndex: requireMatchingIndex) else { return nil }
        return delivery
    }

    struct BranchPlan {
        var send = [String: String]()
        var receive = [String: String]()
        var deleteLocal = [String: String]()
        var deleteRemote = [String: String]()
        var detachSend = [String: String]()
        var detachReceive = [String: String]()
        var detachDeleteLocal = [String: String]()
        var detachDeleteRemote = [String: String]()
        var reviews = [GitBranchReview]()
        var hasUpdates: Bool { !send.isEmpty || !receive.isEmpty || !deleteLocal.isEmpty || !deleteRemote.isEmpty }
    }

    /// Resolve ancestry where each tip lives, before publishing any refs. A
    /// conflicting or occupied branch must not hold up unrelated safe updates.
    func branchPlan(_ state: State, agreed: [String: String]?) async throws -> BranchPlan {
        _ = try state.common(allowPendingBranches: true)
        let a = state.local, b = state.remote
        async let here = local.compare(a, with: b)
        async let there = remote.compare(b, with: a)
        let (left, right) = try await (here, there)
        var plan = BranchPlan()
        for name in Set(a.branches.keys).union(b.branches.keys).sorted() {
            let mac = a.branches[name], server = b.branches[name]
            guard mac != server else { continue }
            if left.collisions.contains(name) || right.collisions.contains(name) {
                plan.reviews.append(state.review(name, .collision))
                continue
            }
            let send = server == nil || left.ahead.contains(name)
            let receive = mac == nil || right.ahead.contains(name)
            let macOccupied = left.occupied.contains(name)
            let serverOccupied = right.occupied.contains(name)
            let macWT = macOccupied ? (left.occupiedWorktrees[name] ?? left.occupiedLocations[name].map { GitOccupiedWorktree(path: $0, state: .invalid) }) : nil
            let serverWT = serverOccupied ? (right.occupiedWorktrees[name] ?? right.occupiedLocations[name].map { GitOccupiedWorktree(path: $0, state: .invalid) }) : nil
            if send != receive {
                // Absent on one side while the surviving side is still at the last agreed tip:
                // auto-delete if already merged (strict ancestor or patch-equivalent) and either
                // unoccupied or held only by a clean idle linked worktree (which is safely detached).
                if (mac == nil || server == nil), let old = agreed?[name], old == (mac ?? server) {
                    let survivor: GitBranchReview.Destination = mac != nil ? .mac : .server
                    let survivorOccupied = survivor == .mac ? macOccupied : serverOccupied
                    let survivorWT = survivor == .mac ? macWT : serverWT
                    let mergeStatus = survivor == .mac ? left.mergeStatus(for: name) : right.mergeStatus(for: name)
                    if mergeStatus != .unmerged {
                        if !survivorOccupied {
                            if survivor == .mac {
                                plan.deleteLocal[name] = old
                            } else {
                                plan.deleteRemote[name] = old
                            }
                            continue
                        }
                        if let wt = survivorWT, wt.canDetach {
                            if survivor == .mac {
                                plan.deleteLocal[name] = old
                                plan.detachDeleteLocal[name] = wt.path
                            } else {
                                plan.deleteRemote[name] = old
                                plan.detachDeleteRemote[name] = wt.path
                            }
                            continue
                        }
                    }
                    if macOccupied && serverOccupied && macWT?.canDetach != true && serverWT?.canDetach != true {
                        plan.reviews.append(state.review(name, .occupied,
                                                         localWorktree: macWT, remoteWorktree: serverWT,
                                                         mergeStatus: mergeStatus,
                                                         canUpdateMac: false, canUpdateServer: false))
                    } else {
                        plan.reviews.append(state.review(name, .deleted, updating: survivor,
                                                         localWorktree: macWT, remoteWorktree: serverWT,
                                                         mergeStatus: mergeStatus,
                                                         canUpdateMac: !macOccupied, canUpdateServer: !serverOccupied))
                    }
                    continue
                }
                // A known rewind is also a possible fast-forward in the
                // opposite direction. Don't silently undo a deliberate reset.
                if mac != nil, server != nil, let old = agreed?[name], old == (send ? mac : server) {
                    if macOccupied && serverOccupied && macWT?.canDetach != true && serverWT?.canDetach != true {
                        plan.reviews.append(state.review(name, .occupied,
                                                         localWorktree: macWT, remoteWorktree: serverWT,
                                                         canUpdateMac: false, canUpdateServer: false))
                    } else {
                        plan.reviews.append(state.review(name, .rewound,
                                                         localWorktree: macWT, remoteWorktree: serverWT,
                                                         canUpdateMac: !macOccupied, canUpdateServer: !serverOccupied))
                    }
                } else if send ? serverOccupied : macOccupied {
                    let targetDest: GitBranchReview.Destination = send ? .server : .mac
                    let targetWT = send ? serverWT : macWT
                    let targetOld = send ? server : mac
                    if let old = targetOld, agreed?[name] == old, let wt = targetWT, wt.canDetach {
                        if send {
                            plan.send[name] = mac
                            plan.detachSend[name] = wt.path
                        } else {
                            plan.receive[name] = server
                            plan.detachReceive[name] = wt.path
                        }
                    } else {
                        plan.reviews.append(state.review(name, .occupied, updating: targetDest,
                                                         localWorktree: send ? nil : macWT,
                                                         remoteWorktree: send ? serverWT : nil,
                                                         canUpdateMac: send ? true : false,
                                                         canUpdateServer: send ? false : true))
                    }
                } else if send {
                    plan.send[name] = mac
                } else {
                    plan.receive[name] = server
                }
                continue
            }
            // Only the peer still at the previous common tip gets a single recommended direction.
            // When both sides moved, let the user choose either non-occupied or cleanly detachable direction.
            let old = agreed?[name]
            if let old, old == mac || old == server {
                let updateMac = old == mac
                let targetWT = updateMac ? macWT : serverWT
                if updateMac ? macOccupied : serverOccupied {
                    if targetWT?.canDetach == true {
                        plan.reviews.append(state.review(name, .divergent, updating: updateMac ? .mac : .server,
                                                         localWorktree: updateMac ? macWT : nil,
                                                         remoteWorktree: updateMac ? nil : serverWT,
                                                         canUpdateMac: !updateMac, canUpdateServer: updateMac))
                    } else {
                        plan.reviews.append(state.review(name, .occupied, updating: updateMac ? .mac : .server,
                                                         localWorktree: updateMac ? macWT : nil,
                                                         remoteWorktree: updateMac ? nil : serverWT,
                                                         canUpdateMac: !updateMac, canUpdateServer: updateMac))
                    }
                } else {
                    plan.reviews.append(state.review(name, .divergent, updating: updateMac ? .mac : .server))
                }
            } else {
                if macOccupied && serverOccupied && macWT?.canDetach != true && serverWT?.canDetach != true {
                    plan.reviews.append(state.review(name, .occupied,
                                                     localWorktree: macWT, remoteWorktree: serverWT,
                                                     canUpdateMac: false, canUpdateServer: false))
                } else {
                    plan.reviews.append(state.review(name, .divergent,
                                                     localWorktree: macWT, remoteWorktree: serverWT,
                                                     canUpdateMac: !macOccupied, canUpdateServer: !serverOccupied))
                }
            }
        }
        return plan
    }

    @discardableResult
    func syncBranches(_ state: State, agreed: [String: String]? = nil,
                      authorize: @Sendable () async throws -> Void) async throws -> BranchPlan {
        var plan = try await branchPlan(state, agreed: agreed)
        var mac = state.local
        var server = state.remote
        if !plan.send.isEmpty {
            try await authorize()
            server = try await local.transfer(mac, to: remote, expecting: server,
                                              branchUpdates: plan.send, detachWorktrees: plan.detachSend,
                                              beforeApplying: authorize)
        }
        if !plan.receive.isEmpty {
            try await authorize()
            mac = try await remote.transfer(server, to: local, expecting: mac,
                                            branchUpdates: plan.receive, detachWorktrees: plan.detachReceive,
                                            beforeApplying: authorize)
        }
        if (!plan.send.isEmpty || !plan.receive.isEmpty),
           plan.reviews.contains(where: { $0.kind == .deleted }) {
            let followUp = try await branchPlan(State(local: mac, remote: server), agreed: agreed)
            plan.deleteLocal.merge(followUp.deleteLocal) { _, new in new }
            plan.deleteRemote.merge(followUp.deleteRemote) { _, new in new }
            plan.detachDeleteLocal.merge(followUp.detachDeleteLocal) { _, new in new }
            plan.detachDeleteRemote.merge(followUp.detachDeleteRemote) { _, new in new }
            plan.reviews = followUp.reviews
        }
        if !plan.deleteRemote.isEmpty {
            try await authorize()
            server = try await remote.deleteMergedBranches(server, incoming: mac, branches: plan.deleteRemote,
                                                           detachWorktrees: plan.detachDeleteRemote,
                                                           beforeApplying: authorize)
        }
        if !plan.deleteLocal.isEmpty {
            try await authorize()
            mac = try await local.deleteMergedBranches(mac, incoming: server, branches: plan.deleteLocal,
                                                       detachWorktrees: plan.detachDeleteLocal,
                                                       beforeApplying: authorize)
        }
        return plan
    }
}
