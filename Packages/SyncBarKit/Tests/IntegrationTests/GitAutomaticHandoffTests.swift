import Foundation
import SyncthingKit
import Testing
@testable import SyncCore

@Suite(.enabled(if: syncthingBinary != nil))
struct GitAutomaticHandoffTests {
    @Test func enrollsOnlyMatchingIndexedPairsAndRemembersOptOutOnLaterDiscovery() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            let store = SessionStore(file: directory.appending(path: "memory.json"))
            let include = "/Private\nscratch\n"
            try mac.file("Docs/sync-ignore.txt").write(include)
            try await mac.client.scan("docs")
            try await eventually("ignore file arrived") { box.file("Docs/sync-ignore.txt").text == include }
            for node in nodes {
                try await node.client.setIgnores("docs", ["// projects", "/A/.git", "#include sync-ignore.txt"])
                _ = try Checkout(at: node.file("Docs/A"))
                // Included, shared exclusions must also work during Git's saved-files comparison.
                try node.file("Docs/A/scratch").write(node.name)
                try await node.client.scan("docs")
            }
            try await enable(session, box)
            for node in nodes {
                let rules = try await node.client.ignores("docs")
                #expect(rules.ignore == ["// projects", ".git", "/A/.git", "#include sync-ignore.txt"])
                #expect(GitHandoffRule.all.protects(rules))
                for name in ["Group/B", "Private"] { _ = try Checkout(at: node.file("Docs/" + name)) }
            }
            let source = try Checkout(at: mac.file("Docs/OnlyHere"))
            try source.git("switch", "-q", "-c", "feature/launch")
            try source.git("commit", "--allow-empty", "-m", "local commit")
            try source.git("remote", "add", "origin", "https://example.invalid/project")
            try source.git("config", "syncbar.private", "local-only")
            try source.url.appending(path: ".git/hooks/pre-commit").write("local hook")
            try source.file.write("staged")
            try source.git("add", "file")
            try source.file.write("saved edits")
            try source.url.appending(path: "untracked").write("new work")
            let a = try Checkout(at: mac.file("Docs/Diverged"))
            let b = try Checkout(at: box.file("Docs/Diverged"))
            try b.git("commit", "--allow-empty", "-m", "server only")
            let here = try a.git("rev-parse", "HEAD"), there = try b.git("rev-parse", "HEAD")
            try await scan(nodes, session, paths: ["A", "Group/B", "Diverged", "OnlyHere"])
            let destination = Checkout(existing: box.file("Docs/OnlyHere"))
            try await eventually("the files arrive before Git setup") {
                destination.file.text == "saved edits" && destination.url.appending(path: "untracked").text == "new work"
            }
            let savedID = try self.fileID(destination.file)
            try await session.checkAllWhenIdle()
            let snapshot = await session.makeSnapshot()
            let auto = try #require(snapshot.gitAutomation["docs"])
            #expect(auto.isEnabled)
            #expect(auto.skipped.keys.sorted() == ["Diverged", "Private"])
            #expect(snapshot.gitHandoffs.map(\.handoff.path).sorted() == ["A", "Group/B", "OnlyHere"])
            #expect(try a.git("rev-parse", "HEAD") == here)
            #expect(try b.git("rev-parse", "HEAD") == there)
            try #require(box.file("Docs/OnlyHere/.git").exists)
            #expect(try destination.git("branch", "--show-current") == "feature/launch")
            #expect(try destination.git("rev-parse", "HEAD") == source.git("rev-parse", "HEAD"))
            #expect(try destination.git("rev-parse", "HEAD^") == source.git("rev-parse", "HEAD^"))
            #expect(try destination.git("show", ":file") == "staged")
            #expect(try self.fileID(destination.file) == savedID)
            #expect(destination.file.text == "saved edits")
            #expect(destination.url.appending(path: "untracked").text == "new work")
            #expect(try destination.git("remote").isEmpty)
            #expect(!destination.url.appending(path: ".git/hooks/pre-commit").exists)
            #expect(destination.url.appending(path: ".git/config").text?.contains("local-only") == false)
            try destination.git("fsck", "--full", "--no-dangling")
            let optOut = try #require(snapshot.gitHandoffs.first { $0.handoff.path == "A" })
            try await session.disableGitHandoff(optOut.handoff)
            #expect(store.load().gitDiscovery["docs"]?.excluded == ["A"])

            for node in nodes { _ = try Checkout(at: node.file("Docs/New")) }
            try await scan(nodes, session, paths: ["New"])
            try await eventually("discovery picks up new repos automatically") {
                await session.runDueHandoffs(discover: true)
                return await session.makeSnapshot().gitHandoffs.contains { $0.handoff.path == "New" }
            }
            #expect(store.load().gitHandoffs.map(\.handoff.path).sorted() == ["Group/B", "New", "OnlyHere"])
            #expect(await session.makeSnapshot().gitAutomation["docs"]?.excluded == ["A"])
            try await session.setIgnorePatterns("docs", ["!.git/HEAD", "#include sync-ignore.txt"])
            #expect(try await mac.client.ignores("docs").ignore == [".git", "!.git/HEAD", "#include sync-ignore.txt"])
        }
    }

    @Test func serverCreatedReposArriveWithoutACommitAndTheFirstCommitCanComeBack() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            try await enable(session, box)
            let store = SessionStore(file: directory.appending(path: "memory.json"))
            let name = "Apps/Server project"
            let source = try Checkout(at: box.file("Docs/" + name), unborn: true)
            try source.git("symbolic-ref", "HEAD", "refs/heads/preview")
            try source.file.write("first stage")
            try source.git("add", "file")
            try source.file.write("still unstaged")
            let destination = Checkout(existing: mac.file("Docs/" + name))
            try await scan(nodes, session, paths: [name])
            try await eventually("saved edits arrive") { destination.file.text == "still unstaged" }
            let savedID = try self.fileID(destination.file)
            try await eventually("automatic discovery creates the Mac checkout") {
                await session.runDueHandoffs(discover: true)
                return store.load().gitHandoffs.first?.handoff.path == name
            }
            let record = try #require(store.load().gitHandoffs.first)
            #expect(record.baseline.revision.commit.isEmpty)
            #expect(try destination.git("branch", "--show-current") == "preview")
            #expect(try destination.git("show", ":file") == "first stage")
            #expect(try self.fileID(destination.file) == savedID)
            #expect(destination.file.text == "still unstaged")
            try destination.git("commit", "-m", "first commit on the Mac")
            let commit = try destination.git("rev-parse", "HEAD")
            try await eventually("the first commit returns to the server") {
                await session.runDueHandoffs()
                return store.load().gitHandoffs.first?.baseline.revision.commit == commit
            }
            #expect(try source.git("rev-parse", "HEAD") == commit)
            #expect(try source.git("show", "HEAD:file") == "first stage")
            #expect(source.file.text == "still unstaged")

            // Removing the peer's metadata after an explicit opt-out must not re-create it.
            try await session.disableGitHandoff(record.handoff)
            try FileManager.default.moveItem(at: destination.url.appending(path: ".git"), to: directory.appending(path: "aside"))
            try await session.checkAllWhenIdle()
            #expect(!destination.url.appending(path: ".git").exists)
            #expect(store.load().gitDiscovery["docs"]?.excluded == [name])
            #expect(store.load().gitHandoffs.isEmpty)
        }
    }

    @Test func creationSkipsUnsafeDestinationsWithoutDisturbingFilesOrExistingGitData() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            for node in nodes {
                // An exclusion keeps the tracked file different even after file sync finishes.
                try await node.client.setIgnores("docs", ["/Private", "/Unmatched/file"])
            }
            try await enable(session, box)
            let indexed = ["Pointer", "Link", "Unmatched", "Conflict", "Existing"]
            for name in indexed + ["Private"] { _ = try Checkout(at: mac.file("Docs/" + name)) }
            let pointer = box.file("Docs/Pointer/.git")
            try pointer.write("gitdir: ../someone-else\n")
            let external = directory.appending(path: "link-target")
            try external.appending(path: "marker").write("untouched")
            let link = box.file("Docs/Link/.git")
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
            try box.file("Docs/Existing/.git/marker").write("old metadata")
            try box.file("Docs/Unmatched/file").write("only on the server")
            let conflict = "Docs/Conflict/file.sync-conflict-20261227-015512-ABCDEFG"
            try mac.file(conflict).write("separate edits")
            try await scan(nodes, session, paths: indexed)
            try await eventually("the conflict is on both devices") { box.file(conflict).text == "separate edits" }
            try await session.checkAllWhenIdle()
            let snapshot = await session.makeSnapshot()
            let auto = try #require(snapshot.gitAutomation["docs"])
            #expect(snapshot.gitHandoffs.isEmpty)
            #expect(auto.skipped.keys.sorted() == (indexed + ["Private"]).sorted())
            #expect(pointer.text == "gitdir: ../someone-else\n")
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == external.path)
            #expect(try FileManager.default.contentsOfDirectory(atPath: external.path) == ["marker"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: box.file("Docs/Existing/.git").path) == ["marker"])
            #expect(box.file("Docs/Unmatched/file").text == "only on the server")
            #expect(box.file(conflict).text == "separate edits")
            for name in ["Unmatched", "Conflict", "Private"] { #expect(!box.file("Docs/" + name + "/.git").exists) }
        }
    }

    @Test func upgradingAnExistingShareNeedsSeparatePermissionToCreateCheckouts() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            try await enable(session, box)
            let store = SessionStore(file: directory.appending(path: "memory.json"))
            #expect(store.load().gitDiscovery["docs"]?.createsCheckouts == true)
            try await session.usePreviousDiscoverySettings()
            #expect(store.load().gitDiscovery["docs"]?.enabled == true)
            #expect(store.load().gitDiscovery["docs"]?.createsCheckouts == nil)
            _ = try Checkout(at: box.file("Docs/First"))
            try await scan(nodes, session, paths: ["First"])
            try await session.checkAllWhenIdle()
            #expect(await session.makeSnapshot().gitAutomation["docs"]?.createsCheckouts == false)
            #expect(!mac.file("Docs/First/.git").exists)
            #expect(store.load().gitHandoffs.isEmpty)

            try await session.setGitCheckoutCreation(folderID: "docs", enabled: true)
            try await session.checkAllWhenIdle()
            #expect(mac.file("Docs/First/.git").exists)
            #expect(store.load().gitHandoffs.map(\.handoff.path) == ["First"])

            try await session.setGitCheckoutCreation(folderID: "docs", enabled: false)
            _ = try Checkout(at: mac.file("Docs/Second"))
            for node in nodes { _ = try Checkout(at: node.file("Docs/Pair")) }
            try await scan(nodes, session, paths: ["First", "Second", "Pair"])
            try await session.checkAllWhenIdle()
            #expect(store.load().gitDiscovery["docs"]?.createsCheckouts == false)
            #expect(!box.file("Docs/Second/.git").exists)
            #expect(store.load().gitHandoffs.map(\.handoff.path).sorted() == ["First", "Pair"])
            #expect(mac.file("Docs/First/.git").exists)
        }
    }

    @Test func aGitMarkerCreatedAfterPreparationIsNeverReplaced() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            try await enable(session, box)
            let source = try Checkout(at: mac.file("Docs/Racing"))
            let old = try source.git("rev-parse", "HEAD")
            try await scan(nodes, session, paths: ["Racing"])
            try await eventually("the working file arrives") { box.file("Docs/Racing/file").text == "initial" }
            let gate = ExportGate()
            await session.holdResponse(at: gate, action: "seedPrepare")
            async let discovery: Void = session.checkAllWhenIdle()
            try await eventually("the receiving repository is staged", within: 15) { await gate.waiting }
            let marker = box.file("Docs/Racing/.git")
            try marker.write("gitdir: ../another-repository\n")
            await gate.release()
            try await discovery
            #expect(marker.text == "gitdir: ../another-repository\n")
            #expect(box.file("Docs/Racing/file").text == "initial")
            #expect(try source.git("rev-parse", "HEAD") == old)
            #expect(await session.makeSnapshot().gitHandoffs.isEmpty)
            #expect(SessionStore(file: directory.appending(path: "memory.json")).load().gitHandoffs.isEmpty)
        }
    }

    private func fileID(_ file: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return try #require(attributes[.systemFileNumber] as? UInt64)
    }

    @Test func automaticChecksTransferNewCommitsAndBackOffAfterDivergence() async throws {
        try await withPair { session, a, b, handoff, store in
            try a.git("commit", "--allow-empty", "-m", "local")
            let commit = try a.git("rev-parse", "HEAD")
            try await eventually("automatic handoff transfers a commit and persists the baseline") {
                await session.runDueHandoffs()
                return store.load().gitHandoffs.first?.baseline.revision.commit == commit
            }
            #expect(try b.git("rev-parse", "HEAD") == commit)
            #expect(b.file.text == "initial")
            try a.git("commit", "--allow-empty", "-m", "next local commit")
            try b.git("commit", "--allow-empty", "-m", "next remote commit")
            let here = try a.git("rev-parse", "HEAD"), there = try b.git("rev-parse", "HEAD")
            try await eventually("concurrent commits block handoff") {
                await session.runDueHandoffs()
                return await session.gitChecks[handoff.id]?.phase == .blocked
            }
            let failure = try #require(await session.gitFailures[handoff.id])
            #expect(failure.count == 1)
            #expect(failure.retry > Date.now)
            await session.runDueHandoffs(discover: true)
            let skipped = await session.gitFailures[handoff.id]
            #expect(skipped?.retry == failure.retry)
            try await session.checkAllWhenIdle()
            let manual = await session.gitFailures[handoff.id]
            #expect(manual?.count == 2)
            #expect(store.load().gitHandoffs.first?.baseline.revision.commit == commit)
            #expect(try a.git("rev-parse", "HEAD") == here)
            #expect(try b.git("rev-parse", "HEAD") == there)
        }
    }

    @Test func excludingAnEnrolledRepoBlocksTransferAndManualSetup() async throws {
        try await withPair { session, a, b, handoff, store in
            let original = try b.git("rev-parse", "HEAD")
            try await session.setIgnorePatterns("docs", ["/Repo"])
            try await eventually("the share is idle and the repository is no longer indexed") {
                let scope = try? await session.automaticAccess(handoff, expected: nil, candidates: ["Repo"])
                return scope?.indexed.isEmpty == true
            }
            try a.git("commit", "--allow-empty", "-m", "local")
            try await session.checkAllWhenIdle()
            let status = try #require(await session.makeSnapshot().gitHandoffs.first)
            #expect(status.phase == .blocked)
            #expect(status.message.contains("indexed"))
            #expect(try b.git("rev-parse", "HEAD") == original)
            #expect(store.load().gitHandoffs.first?.baseline.revision.commit == original)

            // Match both histories again so only the index gate can prevent setup.
            try await session.disableGitHandoff(handoff)
            try b.git("commit", "--allow-empty", "-m", "local")
            #expect(try a.git("rev-parse", "HEAD") == b.git("rev-parse", "HEAD"))
            await #expect(throws: ActionError.self) { try await session.enableGitHandoff(handoff) }
            #expect(store.load().gitHandoffs.isEmpty)
        }
    }

    @Test func pauseCompletesDuringExportAndInvalidatesThePendingTransfer() async throws {
        try await withPair { session, a, b, _, store in
            let before = store.load().gitHandoffs
            let original = try b.git("rev-parse", "HEAD")
            try a.git("commit", "--allow-empty", "-m", "local")
            let gate = ExportGate()
            await session.holdResponse(at: gate, action: "export")
            async let check: Void = session.runDueHandoffs()
            try await eventually("the sender has exported the pack", within: 10) { await gate.waiting }
            try await session.pause(until: nil)
            let pausedDuringExport = await gate.waiting
            await gate.release()
            await check
            #expect(pausedDuringExport)
            #expect(store.load().gitHandoffs == before)
            #expect(try b.git("rev-parse", "HEAD") == original)
            #expect(await session.makeSnapshot().gitHandoffs.first?.phase != .ready)
        }
    }

    private func enable(_ session: SyncSession, _ box: LocalNode) async throws {
        let root = GitHandoff(folderID: "docs", serverID: box.id, path: "")
        try await eventually("the share is ready for setup") { (try? await session.handoffLocations(root)) != nil }
        try await session.setAutomaticGitHandoff(folderID: "docs", enabled: true)
        try await eventually("both ignore rules are active after rescanning") {
            (try? await session.automaticAccess(root, expected: nil)) != nil
        }
    }

    private func scan(_ nodes: [LocalNode], _ session: SyncSession, paths: [String]) async throws {
        for node in nodes { try await node.client.scan("docs") }
        let root = GitHandoff(folderID: "docs", serverID: nodes[1].id, path: "")
        try await eventually("the repos are indexed and both devices are idle") {
            (try? await session.automaticAccess(root, expected: nil, candidates: paths))?.indexed == Set(paths)
        }
        try await session.wait("saved files are in sync") { $0.status == .upToDate }
    }

    private func withPair(_ body: @Sendable (SyncSession, Checkout, Checkout, GitHandoff, SessionStore) async throws -> Void) async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            try await enable(session, nodes[1])
            let a = try Checkout(at: nodes[0].file("Docs/Repo")), b = try Checkout(at: nodes[1].file("Docs/Repo"))
            try await scan(nodes, session, paths: ["Repo"])
            try await session.checkAllWhenIdle()
            let store = SessionStore(file: directory.appending(path: "memory.json"))
            let record = try #require(store.load().gitHandoffs.first)
            try await body(session, a, b, record.handoff, store)
        }
    }
}

private extension SyncSession {
    func usePreviousDiscoverySettings() throws {
        var discovery = memory.gitDiscovery
        discovery["docs"]?.createsCheckouts = nil
        try saveHandoffs(memory.gitHandoffs, discovery: discovery)
    }

    func checkAllWhenIdle() async throws {
        try await eventually("both daemons finish any watcher-initiated rescans") {
            do {
                try await self.checkAllGitHandoffs(folderID: "docs")
                return true
            } catch is GitHandoffWait { return false }
        }
    }

    func holdResponse(at gate: ExportGate, action: String) {
        struct Request: Decodable { let action: String }
        runGitHandoff = { script, request, _, timeout in
            let result = try await GitHandoffTransport.run(script: script, request: request, on: nil, timeout: timeout)
            if (try? JSONDecoder().decode(Request.self, from: request))?.action == action {
                try await gate.hold()
            }
            return result
        }
        runGitFramed = { script, request, _, timeout in
            try await GitHandoffTransport.runFramed(script: script, request: request, on: nil, idleTimeout: timeout)
        }
        runGitStream = { script, senderRequest, _, makeReceiverRequest, _, timeout in
            let result = try await GitHandoffTransport.stream(script: script, senderRequest: senderRequest, from: nil,
                                                              makeReceiverRequest: makeReceiverRequest, to: nil, idleTimeout: timeout)
            let reqAction = (try? JSONDecoder().decode(Request.self, from: senderRequest))?.action
            let matched = (action == "export" && reqAction == "exportStream" && result.receiverResponse != nil)
                || (action == "seedPrepare" && reqAction == "seedExportStream" && result.receiverResponse != nil)
            if matched {
                try await gate.hold()
            }
            return result
        }
    }

    /// Advance only the scheduling deadlines, leaving any failure backoff in place.
    func runDueHandoffs(discover: Bool = false) async {
        if discover { gitScans["docs"] = .distantPast }
        for record in memory.gitHandoffs { gitChecks[record.handoff.id]?.checkedAt = .distantPast }
        await checkGitHandoffs()
    }
}

private actor ExportGate {
    private(set) var waiting = false
    func hold() async throws {
        waiting = true
        defer { waiting = false }
        try await eventually("pause completed while export was held", within: 10) { await !self.waiting }
    }
    func release() { waiting = false }
}
