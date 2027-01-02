import Foundation
import ServerSetup

struct GitCheckout: Codable, Equatable, Sendable {
    let identity: String
    var legacyIdentity: String? = nil
    let git: GitCheckpoint
    let files: String
    // All local heads, including HEAD's target. Keep the active checkpoint
    // separate so existing enrollments and rewrite safeguards still apply.
    var branches: [String: String] = [:]
    // Paths and commits recorded by this index. The nested checkout may
    // independently be on a newer commit and have its own staged work.
    var submodules: [String: String]?
}

struct GitDigestCache: Codable, Sendable {
    let stamp: String
    let files: String
}

struct GitFileMismatch: LocalizedError {
    var listing: String? = nil
    var intent: String? = nil
    var errorDescription: String? { GitHandoffPair.State.filesDiffer }
}

/// Transfer objects reachable from local branches and the staged tree.
/// Neither the shell nor SSH sees a path, ref name or revision as a command argument.
struct GitHandoffPeer: Sendable {
    typealias Runner = @Sendable (String, Data, SSHTarget?, Duration) async throws -> Data
    typealias FramedRunner = @Sendable (String, Data, SSHTarget?, Duration) async throws -> Data
    typealias StreamRunner = @Sendable (
        String,
        Data,
        SSHTarget?,
        @escaping @Sendable (Data) throws -> Data?,
        SSHTarget?,
        Duration
    ) async throws -> GitHandoffTransport.StreamResult

    var root: String
    var path: String
    var target: SSHTarget?
    var run: Runner = GitHandoffTransport.run
    var runFramed: FramedRunner = GitHandoffTransport.runFramed
    var runStream: StreamRunner = GitHandoffTransport.stream
    var exclusions: [String] = []
    var enrollments: [String: String] = [:]

    struct BlobCandidate: Codable, Equatable, Sendable {
        let path: String
        let oid: String
        let size: Int64
    }

    private struct Request: Encodable {
        let action: String
        var root = ""
        var path = ""
        var expected: GitCheckout?
        var base: String?
        var incoming: GitCheckout?
        var tree: String?
        var pack: String?
        var baseline: GitCheckpoint?
        var listing: String?
        var intent: String?
        var cache: GitDigestCache?
        var directory: String?
        var token: String?
        var fingerprint: String?
        var avoidRoots: [String]?
        var exclusions: [String] = []
        var excludeBlobs: [String]?
        var skipReuse: Bool?
        var candidates: [BlobCandidate]?
        var objectFormat: String?
        var reuseInitialized: Bool?
        var branchUpdates: [String: String]?
        var deleteBranch: String?
        var deleteBranches: [String: String]?
        var detachWorktrees: [String: String]?
        var detachWorktree: String?
        var removeWorktree: String?
        var receiverTips: [String]?
        var reviewedTip: String?
        var reviewedCheckout: GitCheckpoint?
        var advanceOnly: Bool?
        var delivery: GitStageDelivery?
        var mergeParents: [String]?
        var mergeTime: Int64?
        var mergeStamp: String?
        var managedChildren: [String: String]?
    }

    struct Response: Decodable, Sendable {
        var state: GitCheckout?
        var error: String?
        var retryable: Bool?
        var tree: String?
        var pack: String?
        var stamp: String?
        var listing: String?
        var intent: String?
        var differentFiles: Bool?
        var directory: String?
        var fingerprint: String?
        var ready: Bool?
        var ok: Bool?
        var ahead: [String]?
        var merged: [String]?
        var patchMerged: [String]?
        var occupied: [String]?
        var occupiedLocations: [String: String]?
        var occupiedWorktrees: [String: GitOccupiedWorktree]?
        var collisions: [String]?
        var fileDigests: [String: String]?
        var truncated: Bool?
        var lastPath: String?
        var reuse: [BlobCandidate]?
        var have: [String]?
        var objectFormat: String?
        var merge: GitPreparedMerge?

        var cache: GitDigestCache? {
            guard let stamp, let state else { return nil }
            return GitDigestCache(stamp: stamp, files: state.files)
        }

        func checkError(server: Bool) throws {
            if let error { throw ActionError((server ? "Server · " : "This Mac · ") + error, retryable: retryable == true) }
        }

        func checked(server: Bool) throws -> GitCheckout {
            try checkError(server: server)
            guard let state else { throw ActionError("Couldn’t read this checkout.") }
            return state
        }
    }

    private static let script = Bundle.module.url(forResource: "GitHandoff", withExtension: "py")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    /// The helper gets only strict descendants of this checkout on this peer.
    /// Neither a .gitmodules URL nor a directory name grants access.
    private func children(of path: String) -> [String: String]? {
        let prefix = path.isEmpty ? "" : path + "/"
        var children = [String: String]()
        for (candidate, identity) in enrollments where candidate.hasPrefix(prefix) && candidate != path {
            children[String(candidate.dropFirst(prefix.count))] = identity
        }
        return children.isEmpty ? nil : children
    }

    private func encode(_ request: Request) throws -> Data {
        var body = request
        body.root = root
        body.path = path
        body.exclusions = exclusions
        body.managedChildren = children(of: path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(body)
    }

    private func decode(_ raw: Data, server: Bool) throws -> Response {
        guard let response = try? JSONDecoder().decode(Response.self, from: raw) else {
            throw ActionError("Couldn’t verify the Git response. Check Git and Python on both devices.")
        }
        try response.checkError(server: server)
        return response
    }

    private func call(_ request: Request) async throws -> Response {
        guard let script = Self.script else { throw ActionError("Git Handoff is missing from this copy of SyncBar.") }
        // A full integrity check walks all history. Applying a transfer
        // rechecks saved files, including under the index lock.
        let timeout: Duration = switch request.action {
        case "preflight": .seconds(900)
        case "apply", "deleteBranch", "deleteMergedBranches", "seedPublish", "prepareMerge": .seconds(300)
        case "fileDigests": .seconds(20)
        default: .seconds(120)
        }
        let raw = try await run(script, try encode(request), target, timeout)
        return try decode(raw, server: target != nil)
    }

    private func callFramed(_ request: Request, idleTimeout: Duration = .seconds(180)) async throws -> Response {
        guard let script = Self.script else { throw ActionError("Git Handoff is missing from this copy of SyncBar.") }
        let raw = try await runFramed(script, try encode(request), target, idleTimeout)
        return try decode(raw, server: target != nil)
    }

    /// One read-only helper per device for the whole group. Each path still
    /// gets an independent error, Git identity and digest.
    func batch(_ paths: [String], preflight: Bool, cache: [String: GitDigestCache]) async throws -> [Response] {
        guard let script = Self.script else { throw ActionError("Git Handoff is missing from this copy of SyncBar.") }
        let requests = paths.map { Request(action: preflight ? "preflight" : "inspect", root: root,
                                           path: $0, cache: cache[$0], exclusions: exclusions,
                                           managedChildren: children(of: $0)) }
        let data = try await run(script, JSONEncoder().encode(requests), target, .seconds(preflight ? 1800 : 300))
        guard let results = try? JSONDecoder().decode([Response].self, from: data), results.count == paths.count else {
            throw ActionError("Couldn’t verify the Git checks on both devices.")
        }
        return results
    }

    func inspect(preflight: Bool = false) async throws -> GitCheckout {
        guard let state = try await call(Request(action: preflight ? "preflight" : "inspect")).state else {
            throw ActionError("Couldn’t read this checkout.")
        }
        return state
    }

    /// Construct and check a private repository on the receiving disk. The
    /// separate publish request is the only operation that can install .git.
    /// Streams raw Git pack frames directly with no size cap and reuses large
    /// working-tree files that Syncthing already delivered to the receiver.
    func createCheckout(on receiver: Self, avoiding otherShares: [String] = [],
                        onPackBytes: (@Sendable (Int64) -> Void)? = nil,
                        authorize: @Sendable ([String]) async throws -> Void) async throws -> GitCheckout {
        guard let script = Self.script else { throw ActionError("Git Handoff is missing from this copy of SyncBar.") }
        guard let directory = try await receiver.call(Request(action: "seedProbe")).directory else {
            throw ActionError("Couldn’t verify the receiving folder.")
        }
        let source = try await inspect(preflight: true)
        let submodules = (source.submodules ?? [:]).keys.sorted()
        try await authorize(submodules)
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let senderIsServer = target != nil
        let receiverIsServer = receiver.target != nil

        func runSeedStream(excludeBlobs: [String]?, skipReuse: Bool, reuseInitialized: Bool) async throws -> GitHandoffTransport.StreamResult {
            let senderData = try encode(Request(action: "seedExportStream", expected: source,
                                                excludeBlobs: excludeBlobs, skipReuse: skipReuse))
            let receiverCopy = receiver
            let result = try await runStream(script, senderData, target, { headerData in
                let header = try receiverCopy.decode(headerData, server: senderIsServer)
                if header.reuse != nil { return nil }
                guard header.ready == true, let tree = header.tree else {
                    throw ActionError("Git couldn’t prepare the new checkout.")
                }
                return try receiverCopy.encode(Request(
                    action: "seedPrepareStream",
                    incoming: source,
                    tree: tree,
                    intent: header.intent,
                    directory: directory,
                    token: token,
                    avoidRoots: otherShares,
                    reuseInitialized: reuseInitialized
                ))
            }, receiver.target, .seconds(180))
            return result
        }

        do {
            var streamResult = try await runSeedStream(excludeBlobs: nil, skipReuse: false, reuseInitialized: false)
            let firstHeader = try decode(streamResult.senderHeader, server: senderIsServer)
            if let candidates = firstHeader.reuse, !candidates.isEmpty {
                try await authorize(submodules)
                let reused = try await receiver.callFramed(Request(
                    action: "seedReuse",
                    incoming: source,
                    directory: directory,
                    token: token,
                    avoidRoots: otherShares,
                    candidates: candidates,
                    objectFormat: firstHeader.objectFormat
                ))
                let have = reused.have ?? []
                try await authorize(submodules)
                streamResult = try await runSeedStream(excludeBlobs: have, skipReuse: true, reuseInitialized: true)
            }
            onPackBytes?(streamResult.packBytes)

            guard let trailerData = streamResult.senderTrailer else {
                if let rData = streamResult.receiverResponse { _ = try receiver.decode(rData, server: receiverIsServer) }
                throw ActionError("Git couldn’t prepare the new checkout.")
            }
            let trailer = try decode(trailerData, server: senderIsServer)
            guard trailer.state == source else {
                throw ActionError("The sending repository changed. Check again after syncing.")
            }
            guard let rData = streamResult.receiverResponse else {
                throw ActionError("Git couldn’t prepare the new checkout.")
            }
            let prepared = try receiver.decode(rData, server: receiverIsServer)
            guard let fingerprint = prepared.fingerprint, try await inspect() == source else {
                throw ActionError("The sending repository changed. Check again after syncing.")
            }
            try await authorize(submodules)
            try Task.checkCancellation()
            _ = try await receiver.call(Request(action: "seedPublish", incoming: source, directory: directory,
                                                token: token, fingerprint: fingerprint, avoidRoots: otherShares))
        } catch {
            // Cancellation should not prevent disposal of the private staging
            // directory. Discard never operates on the installed .git.
            _ = await Task.detached {
                try? await receiver.call(Request(action: "seedDiscard", token: token, avoidRoots: otherShares))
            }.value
            throw error
        }
        return source
    }

    struct BranchComparison {
        let ahead: Set<String>
        let merged: Set<String>
        let patchMerged: Set<String>
        let occupied: Set<String>
        let occupiedLocations: [String: String]
        let occupiedWorktrees: [String: GitOccupiedWorktree]
        let collisions: Set<String>

        func mergeStatus(for branch: String) -> GitBranchMergeStatus {
            if merged.contains(branch) { return .ancestor }
            if patchMerged.contains(branch) { return .patchMerged }
            return .unmerged
        }
    }

    func compare(_ source: GitCheckout, with other: GitCheckout) async throws -> BranchComparison {
        let result = try await call(Request(action: "ahead", expected: source, incoming: other))
        guard let ahead = result.ahead, let occupied = result.occupied, let collisions = result.collisions else {
            throw ActionError("Couldn’t compare branch histories.")
        }
        return BranchComparison(ahead: Set(ahead), merged: Set(result.merged ?? []),
                                patchMerged: Set(result.patchMerged ?? []), occupied: Set(occupied),
                                occupiedLocations: result.occupiedLocations ?? [:],
                                occupiedWorktrees: result.occupiedWorktrees ?? [:],
                                collisions: Set(collisions))
    }

    struct FileDigests: Sendable {
        let state: GitCheckout
        let files: String
        let digests: [Data: String]
        let truncated: Bool
        let lastPath: Data?
    }

    func fileDigests(listing: String? = nil, intent: String? = nil) async throws -> FileDigests {
        let response = try await call(Request(action: "fileDigests", listing: listing, intent: intent))
        guard let state = response.state, let rawDigests = response.fileDigests else {
            throw ActionError("Couldn’t compare saved files.")
        }
        var decoded = [Data: String](minimumCapacity: rawDigests.count)
        for (b64, value) in rawDigests {
            if let key = Data(base64Encoded: b64) { decoded[key] = value }
        }
        let lastPath = response.lastPath.flatMap { Data(base64Encoded: $0) }
        return FileDigests(state: state, files: response.fingerprint ?? state.files, digests: decoded,
                           truncated: response.truncated == true, lastPath: lastPath)
    }

    @discardableResult
    func deleteBranch(_ destination: GitCheckout, incoming: GitCheckout, name: String, tip: String,
                      worktreeResolution: GitWorktreeResolution = .none, worktreePath: String? = nil,
                      beforeApplying: @Sendable () async throws -> Void) async throws -> GitCheckout {
        try await beforeApplying()
        try Task.checkCancellation()
        var request = Request(action: "deleteBranch", expected: destination, incoming: incoming,
                              deleteBranch: name, reviewedTip: tip)
        switch worktreeResolution {
        case .none: break
        case .detach: request.detachWorktree = worktreePath
        case .remove: request.removeWorktree = worktreePath
        }
        let result = try await call(request)
        var expected = destination
        expected.branches.removeValue(forKey: name)
        guard result.state == expected else {
            throw ActionError("The receiving checkout changed during handoff. Compare both copies before switching.")
        }
        return expected
    }

    @discardableResult
    func deleteMergedBranches(_ destination: GitCheckout, incoming: GitCheckout, branches: [String: String],
                              detachWorktrees: [String: String] = [:],
                              beforeApplying: @Sendable () async throws -> Void) async throws -> GitCheckout {
        try await beforeApplying()
        try Task.checkCancellation()
        let result = try await call(Request(action: "deleteMergedBranches", expected: destination, incoming: incoming,
                                            deleteBranches: branches,
                                            detachWorktrees: detachWorktrees.isEmpty ? nil : detachWorktrees))
        var expected = destination
        for name in branches.keys { expected.branches.removeValue(forKey: name) }
        guard result.state == expected else {
            throw ActionError("The receiving checkout changed during handoff. Compare both copies before switching.")
        }
        return expected
    }

    func committedIndex(_ source: GitCheckout, parent: String) async throws -> Bool {
        try await call(Request(action: "committedIndex", expected: source, base: parent)).ok == true
    }

    func confirms(_ delivery: GitStageDelivery, at destination: GitCheckout, from source: GitCheckout,
                  requireMatchingIndex: Bool = true) async throws -> Bool {
        try await call(Request(action: "deliveryMatches", expected: destination, incoming: source,
                               advanceOnly: requireMatchingIndex, delivery: delivery)).ok == true
    }

    func mergeCheck(_ state: GitCheckout, other: GitCheckout, base: String) async throws -> Response {
        try await call(Request(action: "mergeCheck", expected: state, base: base, incoming: other))
    }

    /// Stream just the active branch's objects. Receiving a pack doesn't move a ref.
    /// Include the last shared tip even if neither endpoint has it at a branch anymore.
    func copyMergeTip(_ source: GitCheckout, to receiver: Self, expecting destination: GitCheckout, base: String) async throws {
        guard let script = Self.script else { throw ActionError("Git Handoff is missing from this copy of SyncBar.") }
        let tip = source.git.revision
        let request = try encode(Request(action: "exportStream", expected: source,
                                         branchUpdates: [tip.branch: tip.commit],
                                         receiverTips: Array(destination.branches.values) + [base]))
        let result = try await runStream(script, request, target, { header in
            guard try decode(header, server: target != nil).ready == true else { throw GitHandoffWait() }
            return try receiver.encode(Request(action: "receivePack", expected: destination, incoming: source))
        }, receiver.target, .seconds(180))
        guard let response = result.receiverResponse, try receiver.decode(response, server: receiver.target != nil).ok == true,
              let trailer = result.senderTrailer, try decode(trailer, server: target != nil).state == source else {
            throw GitHandoffWait()
        }
    }

    func prepareMerge(_ state: GitCheckout, other: GitCheckout, base: String,
                      parents: [String], time: Int64) async throws -> GitPreparedMerge? {
        try await call(Request(action: "prepareMerge", expected: state, base: base, incoming: other,
                               mergeParents: parents, mergeTime: time)).merge
    }

    func applyMerge(_ merge: GitPreparedMerge, to state: GitCheckout, stamp: String? = nil) async throws -> GitCheckout {
        var updated = GitCheckout(identity: state.identity, legacyIdentity: state.legacyIdentity,
                                  git: merge.git, files: state.files, branches: state.branches)
        updated.branches[merge.git.revision.branch] = merge.git.revision.commit
        // No baseline or replacement approval. The existing locked transaction
        // must prove this is a fast-forward and back up the old tip and index.
        let result = try await call(Request(action: "apply", expected: state, incoming: updated, tree: merge.tree,
                                            mergeStamp: stamp))
        guard result.state == updated else { throw GitHandoffWait() }
        return updated
    }

    enum Operation {
        case normal
        case stage(token: String)
        case advance(delivery: GitStageDelivery?)
        case recover(delivery: GitStageDelivery)
        case replaceInactive(previous: String)
        case replaceActive(expected: GitCheckpoint)
    }

    @discardableResult
    func transfer(_ source: GitCheckout, to receiver: Self, expecting destination: GitCheckout, baseline: GitCheckpoint? = nil,
                  branchUpdates: [String: String]? = nil, detachWorktrees: [String: String]? = nil,
                  operation: Operation = .normal,
                  knownBaseCommit: String? = nil,
                  onPackBytes: (@Sendable (Int64) -> Void)? = nil,
                  beforeApplying: @Sendable () async throws -> Void) async throws -> GitCheckout {
        guard let script = Self.script else { throw ActionError("Git Handoff is missing from this copy of SyncBar.") }
        let reviewedCheckout: GitCheckpoint? = if case .replaceActive(let expected) = operation { expected } else { nil }
        let detaches = (detachWorktrees?.isEmpty == false) ? detachWorktrees : nil
        var index: Response?
        if source.files != destination.files {
            guard source.git.index != destination.git.index else { throw GitFileMismatch() }
            index = try await call(Request(action: "listing", expected: source))
        }
        let check = try await receiver.call(Request(action: "checkTarget", expected: destination,
                                                    incoming: source, baseline: baseline, listing: index?.listing, intent: index?.intent,
                                                    branchUpdates: branchUpdates, detachWorktrees: detaches,
                                                    reviewedCheckout: reviewedCheckout))
        if check.differentFiles == true { throw GitFileMismatch(listing: index?.listing, intent: index?.intent) }
        guard check.state == destination else { throw ActionError("The receiving checkout changed. Check again.") }

        let senderIsServer = target != nil
        let receiverIsServer = receiver.target != nil
        let receiverTips: [String]? = if branchUpdates != nil {
            Array(destination.branches.values)
        } else if reviewedCheckout != nil {
            Array(Set(Array(destination.branches.values)
                + [destination.git.revision.commit]
                + (knownBaseCommit.map { [$0] } ?? [])).filter { !$0.isEmpty })
        } else {
            nil
        }

        func runExportStream(excludeBlobs: [String]?, skipReuse: Bool) async throws -> GitHandoffTransport.StreamResult {
            let senderData = try encode(Request(
                action: "exportStream",
                expected: source,
                base: destination.git.revision.commit,
                baseline: baseline,
                excludeBlobs: excludeBlobs,
                skipReuse: skipReuse,
                branchUpdates: branchUpdates,
                receiverTips: receiverTips,
                reviewedCheckout: reviewedCheckout
            ))
            let receiverCopy = receiver
            return try await runStream(script, senderData, target, { headerData in
                let header = try receiverCopy.decode(headerData, server: senderIsServer)
                if header.reuse != nil { return nil }
                guard header.ready == true, branchUpdates != nil || header.tree != nil else {
                    throw ActionError("Git couldn’t prepare the staged changes and commits.")
                }
                return try receiverCopy.encode(Request(
                    action: "receivePack",
                    expected: destination,
                    incoming: source,
                    baseline: baseline,
                    branchUpdates: branchUpdates,
                    detachWorktrees: detaches,
                    reviewedCheckout: reviewedCheckout
                ))
            }, receiver.target, .seconds(180))
        }

        var streamResult = try await runExportStream(excludeBlobs: nil, skipReuse: false)
        let firstHeader = try decode(streamResult.senderHeader, server: senderIsServer)
        if let candidates = firstHeader.reuse, !candidates.isEmpty {
            let reused = try await receiver.callFramed(Request(
                action: "reuseBlobs",
                expected: destination,
                incoming: source,
                baseline: baseline,
                candidates: candidates,
                reviewedCheckout: reviewedCheckout
            ))
            let have = reused.have ?? []
            streamResult = try await runExportStream(excludeBlobs: have, skipReuse: true)
        }
        onPackBytes?(streamResult.packBytes)

        if let trailerData = streamResult.senderTrailer {
            let trailer = try decode(trailerData, server: senderIsServer)
            guard trailer.state == source, branchUpdates != nil || trailer.tree != nil else {
                throw ActionError("Git couldn’t prepare the staged changes and commits.")
            }
            guard let rData = streamResult.receiverResponse else {
                throw ActionError("Git couldn’t receive the staged changes and commits.")
            }
            let received = try receiver.decode(rData, server: receiverIsServer)
            guard received.ok == true else {
                throw ActionError("Git couldn’t verify the received objects.")
            }
            try await beforeApplying()
            try Task.checkCancellation()
            var apply = Request(
                action: "apply",
                expected: destination,
                incoming: source,
                tree: trailer.tree,
                baseline: baseline,
                intent: trailer.intent,
                branchUpdates: branchUpdates,
                detachWorktrees: detaches,
                reviewedCheckout: reviewedCheckout
            )
            switch operation {
            case .normal, .replaceActive: break
            case .stage(let token): apply.token = token
            case .advance(let delivery):
                apply.advanceOnly = true
                apply.delivery = delivery
            case .recover(let delivery):
                apply.delivery = delivery
            case .replaceInactive(let previous): apply.reviewedTip = previous
            }
            let result = try await receiver.call(apply)
            var expected = GitCheckout(identity: destination.identity, legacyIdentity: destination.legacyIdentity,
                                       git: source.git, files: source.files, branches: destination.branches,
                                       submodules: source.submodules)
            if let branchUpdates {
                expected.branches.merge(branchUpdates) { _, new in new }
            } else if !source.git.revision.commit.isEmpty {
                expected.branches[source.git.revision.branch] = source.git.revision.commit
            }
            guard result.state == expected else {
                throw ActionError("The receiving checkout changed during handoff. Compare both copies before switching.")
            }
            return expected
        } else {
            if let rData = streamResult.receiverResponse { _ = try receiver.decode(rData, server: receiverIsServer) }
            throw ActionError("Git couldn’t prepare the staged changes and commits.")
        }
    }
}

struct GitHandoffPair: Sendable {
    let local: GitHandoffPeer
    let remote: GitHandoffPeer

    init(_ access: GitHandoffAccess, path: String,
         run: @escaping GitHandoffPeer.Runner,
         runFramed: @escaping GitHandoffPeer.FramedRunner = GitHandoffTransport.runFramed,
         runStream: @escaping GitHandoffPeer.StreamRunner = GitHandoffTransport.stream,
         exclusions: [String] = [], enrollments: [GitHandoffRecord] = []) {
        var here = [String: String](), there = [String: String]()
        for record in enrollments where record.access == access {
            here[record.handoff.path] = record.localIdentity
            there[record.handoff.path] = record.remoteIdentity
        }
        local = GitHandoffPeer(root: access.localRoot, path: path, run: run, runFramed: runFramed, runStream: runStream,
                               exclusions: exclusions, enrollments: here)
        remote = GitHandoffPeer(root: access.remoteRoot, path: path, target: access.target, run: run, runFramed: runFramed,
                                runStream: runStream, exclusions: exclusions, enrollments: there)
    }

    struct State: Sendable, Equatable {
        let local: GitCheckout
        let remote: GitCheckout

        var submodulePaths: [String] {
            Set((local.submodules ?? [:]).keys).union((remote.submodules ?? [:]).keys).sorted()
        }

        func common(allowPendingBranches: Bool = false) throws -> GitCheckpoint {
            guard local.git.revision == remote.git.revision else {
                throw ActionError("The branch or commit differs. Back up both copies and reconcile the histories in Git first.")
            }
            guard local.git.index == remote.git.index else {
                throw ActionError("The staged changes differ. Compare git diff --cached on both devices before continuing.")
            }
            guard local.files == remote.files else { throw ActionError(Self.filesDiffer) }
            guard allowPendingBranches || local.branches == remote.branches else {
                throw ActionError("Local branches differ. Check both repositories again.")
            }
            return local.git
        }

        static let filesDiffer = "Saved files differ. Wait for sync, then check for unsynced files, exclusions or different executable permissions."
        enum Plan { case ready, waiting, send, receive, branches, compareCommit, recoverDelivery, tryMerge }

        func verifyIdentities(_ record: GitHandoffRecord) throws {
            guard local.identity == record.localIdentity || local.legacyIdentity == record.localIdentity,
                  remote.identity == record.remoteIdentity || remote.legacyIdentity == record.remoteIdentity else {
                throw ActionError("A checkout moved or was replaced. Verify both copies and set up Git Handoff again.")
            }
        }

        func plan(since record: GitHandoffRecord, compareWithSender: Bool = false) throws -> Plan {
            try verifyIdentities(record)
            if local.git != remote.git, let delivery = record.delivery, delivery.before == record.baseline {
                let receiver = delivery.fromMac ? remote : local
                let sender = delivery.fromMac ? local : remote
                if receiver.git == delivery.staged,
                   sender.git.revision.branch == delivery.staged.revision.branch,
                   !sender.git.revision.commit.isEmpty {
                    if local.git.index == remote.git.index {
                        return local.files == remote.files ? .compareCommit : .waiting
                    }
                    return (local.files == remote.files || compareWithSender) ? .recoverDelivery : .waiting
                }
            }
            if local.git != remote.git && local.git != record.baseline && remote.git != record.baseline {
                let a = local.git.revision, b = remote.git.revision
                guard a.branch == b.branch else {
                    throw ActionError("Both checkouts changed and are on different branches. Back up both copies and check out the intended branch on both devices.")
                }
                let base = record.baseline.revision
                if record.autoMerge, record.delivery == nil, a.branch == base.branch,
                   !base.commit.isEmpty, !a.commit.isEmpty, !b.commit.isEmpty,
                   a != base, b != base, a != b, local.git.index != remote.git.index, submodulePaths.isEmpty {
                    return local.files == remote.files ? .tryMerge : .waiting
                }
                guard local.git.index == remote.git.index else {
                    let reason = a == b ? "The staging areas differ on “\(a.branch)”." : "Commits and staged changes differ on “\(a.branch)”."
                    throw ActionError("\(reason) Back up both copies and compare git diff --cached and git log on each device. SyncBar left both copies intact.")
                }
                guard !a.commit.isEmpty, !b.commit.isEmpty else {
                    throw ActionError("The first commit and staging changed on both devices. Compare git status and git log before switching.")
                }
                return local.files == remote.files ? .compareCommit : .waiting
            }
            if local.files != remote.files && !(compareWithSender && local.git.index != remote.git.index) { return .waiting }
            if local.git == remote.git { return local.branches == remote.branches ? .ready : .branches }
            return local.git != record.baseline ? .send : .receive
        }
    }

    func read(preflight: Bool = false) async throws -> State {
        async let here = local.inspect(preflight: preflight)
        async let there = remote.inspect(preflight: preflight)
        return try await State(local: here, remote: there)
    }

    func diagnoseFileMismatch(serverName: String,
                              receiverListing: (fromMac: Bool, listing: String, intent: String?)? = nil) async -> String {
        do {
            let localListing = receiverListing.flatMap { !$0.fromMac ? ($0.listing, $0.intent) : nil }
            let remoteListing = receiverListing.flatMap { $0.fromMac ? ($0.listing, $0.intent) : nil }
            async let here = local.fileDigests(listing: localListing?.0, intent: localListing?.1)
            async let there = remote.fileDigests(listing: remoteListing?.0, intent: remoteListing?.1)
            let (left, right) = try await (here, there)
            guard left.files != right.files else { return State.filesDiffer }
            let leftCutoff = left.truncated ? left.lastPath : nil
            let rightCutoff = right.truncated ? right.lastPath : nil
            var macOnly = [Data]()
            var serverOnly = [Data]()
            var diffs = [String]()
            let allPaths = Set(left.digests.keys).union(right.digests.keys).sorted { $0.lexicographicallyPrecedes($1) }
            for pathData in allPaths {
                let l = left.digests[pathData], r = right.digests[pathData]
                guard l != r else { continue }
                let display = String(decoding: pathData, as: UTF8.self)
                if let l, let r {
                    let lParts = l.split(separator: ":", maxSplits: 1)
                    let rParts = r.split(separator: ":", maxSplits: 1)
                    if lParts.count == 2, rParts.count == 2, lParts[1] == rParts[1],
                       (lParts[0] == "F" && rParts[0] == "X") || (lParts[0] == "X" && rParts[0] == "F") {
                        diffs.append("\(display) (executable permission differs)")
                    } else if (lParts.first == "L" || rParts.first == "L") && lParts.first != rParts.first {
                        diffs.append("\(display) (symlink vs file)")
                    } else {
                        diffs.append("\(display) (contents differ)")
                    }
                } else if l != nil {
                    if let rightCutoff, !pathData.lexicographicallyPrecedes(rightCutoff), pathData != rightCutoff { continue }
                    macOnly.append(pathData)
                } else {
                    if let leftCutoff, !pathData.lexicographicallyPrecedes(leftCutoff), pathData != leftCutoff { continue }
                    serverOnly.append(pathData)
                }
            }
            // Detect Unicode NFC vs NFD path normalization differences between macOS and Linux.
            var serverByNFC = [String: [Data]]()
            for pathData in serverOnly {
                let nfc = String(decoding: pathData, as: UTF8.self).precomposedStringWithCanonicalMapping
                serverByNFC[nfc, default: []].append(pathData)
            }
            var matchedServer = Set<Data>()
            for pathData in macOnly {
                let display = String(decoding: pathData, as: UTF8.self)
                let nfc = display.precomposedStringWithCanonicalMapping
                if let counterpart = serverByNFC[nfc]?.first(where: { !matchedServer.contains($0) }) {
                    matchedServer.insert(counterpart)
                    diffs.append("\(nfc) (Unicode filename normalization differs)")
                } else {
                    diffs.append("\(display) (only on This Mac)")
                }
            }
            for pathData in serverOnly where !matchedServer.contains(pathData) {
                let display = String(decoding: pathData, as: UTF8.self)
                diffs.append("\(display) (only on \(serverName))")
            }
            guard !diffs.isEmpty else { return State.filesDiffer }
            let shown = diffs.prefix(3).joined(separator: ", ")
            let suffix = diffs.count > 3 ? ", and \(diffs.count - 3) more" : ""
            return "Saved files differ: \(shown)\(suffix). Wait for sync, or check exclusions and permissions."
        } catch {
            return State.filesDiffer
        }
    }
}
