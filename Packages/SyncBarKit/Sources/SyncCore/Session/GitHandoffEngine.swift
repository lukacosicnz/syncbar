import Foundation
import ServerSetup

struct GitCheckout: Codable, Equatable, Sendable {
    let identity: String
    var legacyIdentity: String? = nil
    let git: GitCheckpoint
    let files: String
}

struct GitDigestCache: Codable, Sendable {
    let stamp: String
    let files: String
}

struct GitFileMismatch: LocalizedError {
    var errorDescription: String? { GitHandoffPair.State.filesDiffer }
}

/// Only transfer objects reachable from the active commit and the staged tree.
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
    }

    struct Response: Decodable, Sendable {
        var state: GitCheckout?
        var error: String?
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
        var reuse: [BlobCandidate]?
        var have: [String]?
        var objectFormat: String?

        var cache: GitDigestCache? {
            guard let stamp, let state else { return nil }
            return GitDigestCache(stamp: stamp, files: state.files)
        }

        func checked(server: Bool) throws -> GitCheckout {
            if let error { throw ActionError((server ? "Server · " : "This Mac · ") + error) }
            guard let state else { throw ActionError("Couldn’t read this checkout.") }
            return state
        }
    }

    private static let script = Bundle.module.url(forResource: "GitHandoff", withExtension: "py")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    private func encode(_ request: Request) throws -> Data {
        var body = request
        body.root = root
        body.path = path
        body.exclusions = exclusions
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(body)
    }

    private func decode(_ raw: Data, server: Bool) throws -> Response {
        guard let response = try? JSONDecoder().decode(Response.self, from: raw) else {
            throw ActionError("Couldn’t verify the Git response. Check Git and Python on both devices.")
        }
        if let error = response.error {
            throw ActionError((server ? "Server · " : "This Mac · ") + error)
        }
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
                                           path: $0, cache: cache[$0], exclusions: exclusions) }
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
                        authorize: @Sendable () async throws -> Void) async throws -> GitCheckout {
        guard let script = Self.script else { throw ActionError("Git Handoff is missing from this copy of SyncBar.") }
        guard let directory = try await receiver.call(Request(action: "seedProbe")).directory else {
            throw ActionError("Couldn’t verify the receiving folder.")
        }
        let source = try await inspect(preflight: true)
        try await authorize()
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
                try await authorize()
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
                try await authorize()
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
            try await authorize()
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

    func transfer(_ source: GitCheckout, to receiver: Self, expecting destination: GitCheckout, baseline: GitCheckpoint? = nil,
                  onPackBytes: (@Sendable (Int64) -> Void)? = nil,
                  beforeApplying: @Sendable () async throws -> Void) async throws {
        guard let script = Self.script else { throw ActionError("Git Handoff is missing from this copy of SyncBar.") }
        var index: Response?
        if source.files != destination.files {
            guard source.git.index != destination.git.index else { throw GitFileMismatch() }
            index = try await call(Request(action: "listing", expected: source))
        }
        let check = try await receiver.call(Request(action: "checkTarget", expected: destination,
                                                    incoming: source, baseline: baseline, listing: index?.listing, intent: index?.intent))
        if check.differentFiles == true { throw GitFileMismatch() }
        guard check.state == destination else { throw ActionError("The receiving checkout changed. Check again.") }

        let senderIsServer = target != nil
        let receiverIsServer = receiver.target != nil

        func runExportStream(excludeBlobs: [String]?, skipReuse: Bool) async throws -> GitHandoffTransport.StreamResult {
            let senderData = try encode(Request(
                action: "exportStream",
                expected: source,
                base: destination.git.revision.commit,
                baseline: baseline,
                excludeBlobs: excludeBlobs,
                skipReuse: skipReuse
            ))
            let receiverCopy = receiver
            return try await runStream(script, senderData, target, { headerData in
                let header = try receiverCopy.decode(headerData, server: senderIsServer)
                if header.reuse != nil { return nil }
                guard header.ready == true, header.tree != nil else {
                    throw ActionError("Git couldn’t prepare the staged changes and commits.")
                }
                return try receiverCopy.encode(Request(
                    action: "receivePack",
                    expected: destination,
                    incoming: source,
                    baseline: baseline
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
                candidates: candidates
            ))
            let have = reused.have ?? []
            streamResult = try await runExportStream(excludeBlobs: have, skipReuse: true)
        }
        onPackBytes?(streamResult.packBytes)

        if let trailerData = streamResult.senderTrailer {
            let trailer = try decode(trailerData, server: senderIsServer)
            guard trailer.state == source, let tree = trailer.tree else {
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
            let result = try await receiver.call(Request(
                action: "apply",
                expected: destination,
                incoming: source,
                tree: tree,
                baseline: baseline,
                intent: trailer.intent
            ))
            guard result.state == GitCheckout(identity: destination.identity, legacyIdentity: destination.legacyIdentity,
                                              git: source.git, files: source.files) else {
                throw ActionError("The receiving checkout changed during handoff. Compare both copies before switching.")
            }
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
         exclusions: [String] = []) {
        local = GitHandoffPeer(root: access.localRoot, path: path, run: run, runFramed: runFramed, runStream: runStream, exclusions: exclusions)
        remote = GitHandoffPeer(root: access.remoteRoot, path: path, target: access.target, run: run, runFramed: runFramed, runStream: runStream, exclusions: exclusions)
    }

    struct State: Sendable, Equatable {
        let local: GitCheckout
        let remote: GitCheckout

        func common() throws -> GitCheckpoint {
            guard local.git.revision == remote.git.revision else {
                throw ActionError("The branch or commit differs. Back up both copies and reconcile the histories in Git first.")
            }
            guard local.git.index == remote.git.index else {
                throw ActionError("The staged changes differ. Compare git diff --cached on both devices before continuing.")
            }
            guard local.files == remote.files else { throw ActionError(Self.filesDiffer) }
            return local.git
        }

        static let filesDiffer = "Saved files differ. Wait for sync, then check for unsynced files, exclusions or different executable permissions."
        enum Plan { case ready, waiting, send, receive }

        func plan(since record: GitHandoffRecord, compareWithSender: Bool = false) throws -> Plan {
            guard local.identity == record.localIdentity || local.legacyIdentity == record.localIdentity,
                  remote.identity == record.remoteIdentity || remote.legacyIdentity == record.remoteIdentity else {
                throw ActionError("A checkout moved or was replaced. Verify both copies and set up Git Handoff again.")
            }
            if local.git != remote.git && local.git != record.baseline && remote.git != record.baseline {
                throw ActionError("Git changed independently on both devices. Stop editing, back up both copies and compare branches, commits and staged changes. SyncBar won’t choose a side.")
            }
            if local.files != remote.files && !(compareWithSender && local.git.index != remote.git.index) { return .waiting }
            if local.git == remote.git { return .ready }
            return local.git != record.baseline ? .send : .receive
        }
    }

    func read(preflight: Bool = false) async throws -> State {
        async let here = local.inspect(preflight: preflight)
        async let there = remote.inspect(preflight: preflight)
        return try await State(local: here, remote: there)
    }
}
