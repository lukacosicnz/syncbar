import Foundation

extension GitHandoffPair.State {
    /// Keep a prior tip only while the branch still exists on both sides.
    /// An old observation cannot vouch for a deleted and recreated branch.
    func agreements(since previous: [String: String]? = nil) -> [String: String] {
        var result = [String: String]()
        for (name, here) in local.branches {
            guard let there = remote.branches[name] else { continue }
            result[name] = here == there ? here : previous?[name]
        }
        return result
    }

    func review(_ name: String, _ kind: GitBranchReview.Kind, updating destination: GitBranchReview.Destination? = nil) -> GitBranchReview {
        GitBranchReview(name: name, kind: kind, localTip: local.branches[name], remoteTip: remote.branches[name],
                        destination: destination, localIdentity: local.identity, remoteIdentity: remote.identity,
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

    func confirmedDelivery(_ state: State, record: GitHandoffRecord, fromMac: Bool) async throws -> GitStageDelivery? {
        let source = fromMac ? state.local : state.remote
        let destination = fromMac ? state.remote : state.local
        guard let delivery = record.delivery, delivery.fromMac == fromMac, delivery.before == record.baseline,
              delivery.staged == destination.git, delivery.before.revision == destination.git.revision,
              delivery.staged.index == source.git.index, source.files == destination.files,
              try await (fromMac ? remote : local).confirms(delivery, at: destination, from: source) else { return nil }
        return delivery
    }

    struct BranchPlan {
        var send = [String: String]()
        var receive = [String: String]()
        var reviews = [GitBranchReview]()
        var hasUpdates: Bool { !send.isEmpty || !receive.isEmpty }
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
            if send != receive {
                // A known rewind is also a possible fast-forward in the
                // opposite direction. Don't silently undo a deliberate reset.
                if mac != nil, server != nil, let old = agreed?[name], old == (send ? mac : server) {
                    plan.reviews.append(state.review(name, .rewound))
                } else if (send ? right : left).occupied.contains(name) {
                    plan.reviews.append(state.review(name, .occupied))
                } else if send {
                    plan.send[name] = mac
                } else {
                    plan.receive[name] = server
                }
                continue
            }
            // Only the peer still at the previous common tip is eligible for
            // an explicitly reviewed replacement. Never move a linked worktree.
            let old = agreed?[name]
            if let old, old == mac || old == server {
                let updateMac = old == mac
                if (updateMac ? left : right).occupied.contains(name) {
                    plan.reviews.append(state.review(name, .occupied))
                } else {
                    plan.reviews.append(state.review(name, .divergent, updating: updateMac ? .mac : .server))
                }
            } else {
                plan.reviews.append(state.review(name, .divergent))
            }
        }
        return plan
    }

    @discardableResult
    func syncBranches(_ state: State, agreed: [String: String]? = nil,
                      authorize: @Sendable () async throws -> Void) async throws -> BranchPlan {
        let plan = try await branchPlan(state, agreed: agreed)
        var server = state.remote
        if !plan.send.isEmpty {
            try await authorize()
            server = try await local.transfer(state.local, to: remote, expecting: state.remote,
                                              branchUpdates: plan.send, beforeApplying: authorize)
        }
        if !plan.receive.isEmpty {
            try await authorize()
            try await remote.transfer(server, to: local, expecting: state.local, branchUpdates: plan.receive,
                                      beforeApplying: authorize)
        }
        return plan
    }
}
