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
        var receiverTips: [String]?
        var reviewedTip: String?
        var reviewedCheckout: GitCheckpoint?
        var advanceOnly: Bool?
        var delivery: GitStageDelivery?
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
        var occupied: [String]?
        var collisions: [String]?
        var reuse: [BlobCandidate]?
        var have: [String]?
        var objectFormat: String?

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
        case "apply", "seedPublish": .seconds(300)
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
        let occupied: Set<String>
        let collisions: Set<String>
    }

    func compare(_ source: GitCheckout, with other: GitCheckout) async throws -> BranchComparison {
        let result = try await call(Request(action: "ahead", expected: source, incoming: other))
        guard let ahead = result.ahead, let occupied = result.occupied, let collisions = result.collisions else {
            throw ActionError("Couldn’t compare branch histories.")
        }
        return BranchComparison(ahead: Set(ahead), occupied: Set(occupied), collisions: Set(collisions))
    }

    func committedIndex(_ source: GitCheckout, parent: String) async throws -> Bool {
        try await call(Request(action: "committedIndex", expected: source, base: parent)).ok == true
    }

    func confirms(_ delivery: GitStageDelivery, at destination: GitCheckout, from source: GitCheckout) async throws -> Bool {
        try await call(Request(action: "deliveryMatches", expected: destination, incoming: source, delivery: delivery)).ok == true
    }

    enum Operation {
        case normal
        case stage(token: String)
        case advance(delivery: GitStageDelivery?)
        case replaceInactive(previous: String)
        case replaceActive(expected: GitCheckpoint)
    }

    @discardableResult
    func transfer(_ source: GitCheckout, to receiver: Self, expecting destination: GitCheckout, baseline: GitCheckpoint? = nil,
                  branchUpdates: [String: String]? = nil, operation: Operation = .normal,
                  knownBaseCommit: String? = nil,
                  onPackBytes: (@Sendable (Int64) -> Void)? = nil,
                  beforeApplying: @Sendable () async throws -> Void) async throws -> GitCheckout {
        guard let script = Self.script else { throw ActionError("Git Handoff is missing from this copy of SyncBar.") }
        let reviewedCheckout: GitCheckpoint? = if case .replaceActive(let expected) = operation { expected } else { nil }
        var index: Response?
        if source.files != destination.files {
            guard source.git.index != destination.git.index else { throw GitFileMismatch() }
            index = try await call(Request(action: "listing", expected: source))
        }
        let check = try await receiver.call(Request(action: "checkTarget", expected: destination,
                                                    incoming: source, baseline: baseline, listing: index?.listing, intent: index?.intent,
                                                    branchUpdates: branchUpdates, reviewedCheckout: reviewedCheckout))
        if check.differentFiles == true { throw GitFileMismatch() }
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
                reviewedCheckout: reviewedCheckout
            )
            switch operation {
            case .normal, .replaceActive: break
            case .stage(let token): apply.token = token
            case .advance(let delivery):
                apply.advanceOnly = true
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
        enum Plan { case ready, waiting, send, receive, branches, compareCommit }

        func verifyIdentities(_ record: GitHandoffRecord) throws {
            guard local.identity == record.localIdentity || local.legacyIdentity == record.localIdentity,
                  remote.identity == record.remoteIdentity || remote.legacyIdentity == record.remoteIdentity else {
                throw ActionError("A checkout moved or was replaced. Verify both copies and set up Git Handoff again.")
            }
        }

        func plan(since record: GitHandoffRecord, compareWithSender: Bool = false) throws -> Plan {
            try verifyIdentities(record)
            if local.git != remote.git && local.git != record.baseline && remote.git != record.baseline {
                let a = local.git.revision, b = remote.git.revision
                guard a.branch == b.branch else {
                    throw ActionError("Both checkouts changed and are on different branches. Back up both copies and check out the intended branch on both devices.")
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
}
