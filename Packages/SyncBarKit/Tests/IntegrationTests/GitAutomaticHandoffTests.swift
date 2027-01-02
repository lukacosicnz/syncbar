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
            #expect(auto.unindexed == ["Private"])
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
            try a.git("switch", "-q", "-c", "offline")
            try a.git("commit", "--allow-empty", "-m", "work on another branch")
            try a.git("switch", "-q", "main")
            try b.git("branch", "server")
            try a.git("commit", "--allow-empty", "-m", "local")
            let commit = try a.git("rev-parse", "HEAD")
            try await eventually("automatic handoff transfers a commit and persists the baseline") {
                await session.runDueHandoffs()
                return store.load().gitHandoffs.first?.baseline.revision.commit == commit
            }
            #expect(try b.git("rev-parse", "HEAD") == commit)
            #expect(try b.git("rev-parse", "offline") == a.git("rev-parse", "offline"))
            #expect(try a.git("rev-parse", "server") == b.git("rev-parse", "server"))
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

    @Test func aLostServerMakesEveryRepoWaitInsteadOfBlockingAndRecoversByItself() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            try await enable(session, box)
            let a = try Checkout(at: mac.file("Docs/Split")), b = try Checkout(at: box.file("Docs/Split"))
            for node in nodes { _ = try Checkout(at: node.file("Docs/Calm")) }
            try await scan(nodes, session, paths: ["Calm", "Split"])
            try await session.checkAllWhenIdle()
            try a.git("commit", "--allow-empty", "-m", "local")
            try b.git("commit", "--allow-empty", "-m", "remote")
            try await eventually("only the diverged repository is blocked") {
                await session.runDueHandoffs()
                return await session.makeSnapshot().phases == ["Split": .blocked, "Calm": .ready]
            }

            // While the server is away, nothing can be resolved. The finding itself isn't forgotten.
            await box.stop()
            let offline = try await session.wait("the server is missed") { $0.servers.first?.isConnected == false }
            #expect(offline.gitHandoffs.count == 2)
            #expect(offline.gitHandoffs.allSatisfy { $0.phase == .waiting && $0.isUnreachable })
            #expect(offline.gitHandoffs.allSatisfy { $0.message.contains("box") })
            #expect(offline.gitHandoffs.first { $0.handoff.path == "Split" }?.local != nil)
            #expect(await session.gitChecks.values.contains { $0.phase == .blocked })

            // A check can fail before Syncthing notices that the server is gone. That says nothing about a repository.
            await #expect(throws: (any Error).self) { try await session.checkAllGitHandoffs(folderID: "docs") }
            let found = await session.gitChecks.values.map(\.phase)
            #expect(found == [.waiting, .waiting])
            #expect(await session.gitFailures.isEmpty)

            try await box.start()
            try await session.wait("both repositories are checked again without help", within: 90) {
                $0.phases == ["Split": .blocked, "Calm": .ready]
            }
        }
    }

    @Test(arguments: [false, true])
    func pausingDuringAFolderCheckBlocksNothing(onlyTheFolder: Bool) async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let login = LoginGate()
            let session = try await GitHandoffGateTests().connect(nodes, directory) { await login.pass() }
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            try await enable(session, nodes[1])
            for node in nodes { for name in ["One", "Two"] { _ = try Checkout(at: node.file("Docs/\(name)")) } }
            try await scan(nodes, session, paths: ["One", "Two"])
            try await session.checkAllWhenIdle()
            #expect(await session.makeSnapshot().phases == ["One": .ready, "Two": .ready])

            await login.close()
            async let check: Void = session.runDueHandoffs()
            try await eventually("the check is logging in", within: 15) { await login.isOccupied }
            if onlyTheFolder { try await session.setFolder("docs", paused: true) } else { try await session.pause(until: nil) }
            await login.open()
            await check
            let paused = await session.makeSnapshot()
            #expect(paused.phases == ["One": .waiting, "Two": .waiting])
            #expect(paused.gitHandoffs.allSatisfy { !$0.isUnreachable })
            #expect(paused.gitAutomation["docs"]?.message == nil)

            // Syncthing can take a moment to report the connection as closed. No check may start until then either.
            await session.runDueHandoffs(discover: true)
            #expect(await session.makeSnapshot().phases == ["One": .waiting, "Two": .waiting])

            if onlyTheFolder { try await session.setFolder("docs", paused: false) } else { try await session.resume() }
            try await session.wait("both repositories are ready again without help", within: 60) { $0.phases == ["One": .ready, "Two": .ready] }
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

    private func withPair(independentCommits: Bool = false,
                          _ body: @Sendable (SyncSession, Checkout, Checkout, GitHandoff, SessionStore) async throws -> Void) async throws {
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
            if independentCommits {
                try a.file.write("new layout")
                try a.git("commit", "-am", "layout")
                try b.url.appending(path: "notes").write("handoff")
                try b.git("add", "notes")
                try b.git("commit", "-m", "notes")
                for node in nodes { try await node.client.scan("docs") }
                try await eventually("Syncthing delivers both independent files") {
                    b.file.text == "new layout" && a.url.appending(path: "notes").text == "handoff"
                }
                try await scan(nodes, session, paths: ["Repo"])
            }
            try await body(session, a, b, record.handoff, store)
        }
    }
}

private extension SyncSession {
    func reloadHandoffs(from store: SessionStore) {
        memory.gitHandoffs = store.load().gitHandoffs
        gitChecks.removeAll()
        gitDigests.removeAll()
        gitFailures.removeAll()
    }

    func usePreviousDiscoverySettings() throws {
        var discovery = memory.gitDiscovery
        discovery["docs"]?.createsCheckouts = nil
        try saveHandoffs(memory.gitHandoffs, discovery: discovery)
    }

    func checkAllWhenIdle() async throws {
        try await eventually("the automatic check and watcher-initiated rescans finish") {
            try await self.checkIfIdle()
        }
    }

    private func checkIfIdle() async throws -> Bool {
        guard !gitBatchFolders.contains("docs") else { return false }
        do {
            try await checkAllGitHandoffs(folderID: "docs")
            return true
        } catch is GitHandoffWait { return false }
    }

    func holdResponse(at gate: ExportGate, action: String, once: Bool = false) {
        struct Request: Decodable { let action: String }
        runGitHandoff = { script, request, _, timeout in
            let result = try await GitHandoffTransport.run(script: script, request: request, on: nil, timeout: timeout)
            let matchedSingle = (try? JSONDecoder().decode(Request.self, from: request))?.action == action
            let matchedBatch = (try? JSONDecoder().decode([Request].self, from: request))?.contains { $0.action == action } == true
            if matchedSingle || matchedBatch {
                try await gate.hold(once: once)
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
    func ageHandoffs(by seconds: TimeInterval) {
        let past = Date.now.addingTimeInterval(-seconds)
        for record in memory.gitHandoffs { gitChecks[record.handoff.id]?.checkedAt = past }
    }

    func elapseMergeWait(_ handoff: GitHandoff) {
        gitChecks[handoff.id]?.mergeWait?.deadline -= .seconds(301)
    }
}

private extension SyncSnapshot {
    var phases: [String: GitHandoffStatus.Phase] {
        Dictionary(uniqueKeysWithValues: gitHandoffs.map { ($0.handoff.path, $0.phase) })
    }
}

/// Holds up whoever logs in to a server while it's closed.
private actor LoginGate {
    private var isClosed = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    var isOccupied: Bool { !waiting.isEmpty }
    func close() { isClosed = true }
    func open() {
        isClosed = false
        for continuation in waiting { continuation.resume() }
        waiting = []
    }
    func pass() async {
        if isClosed { await withCheckedContinuation { waiting.append($0) } }
    }
}

private actor ExportGate {
    private(set) var waiting = false
    private(set) var entered = false
    private var released = false
    func hold(once: Bool = false) async throws {
        if once && (entered || released) { return }
        entered = true
        waiting = true
        defer { waiting = false }
        try await eventually("pause completed while export was held", within: 10) { await !self.waiting }
    }
    func release() {
        released = true
        waiting = false
    }
}

extension GitAutomaticHandoffTests {
    private func withWorkspace(registered: Bool,
                               _ body: @Sendable (SyncSession, [LocalNode], Checkout, Checkout, GitHandoff, GitHandoff, SessionStore) async throws -> Void) async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            try await enable(session, nodes[1])
            for node in nodes {
                let parent = try Checkout(at: node.file("Docs/Workspace"))
                let child = try Checkout(at: parent.url.appending(path: "storefront"))
                try child.git("switch", "-q", "-c", "feature")
                try child.git("commit", "--allow-empty", "-m", "gallery update")
                try child.file.write("staged work")
                try child.git("add", "file")
                try child.file.write("more work")
                if registered { try parent.registerChild("storefront", at: child.git("rev-parse", "HEAD")) }
            }
            let paths = ["Workspace", "Workspace/storefront"]
            try await scan(nodes, session, paths: paths)
            try await session.checkAllWhenIdle()
            let store = SessionStore(file: directory.appending(path: "memory.json"))
            let records = store.load().gitHandoffs
            let parent = try #require(records.first { $0.handoff.path == paths[0] }?.handoff)
            let child = try #require(records.first { $0.handoff.path == paths[1] }?.handoff)
            try await body(session, nodes, Checkout(existing: nodes[0].file("Docs/Workspace")),
                           Checkout(existing: nodes[1].file("Docs/Workspace")), parent, child, store)
        }
    }

    @Test func createsAMissingParentOnlyAfterEnrollingItsExistingChild() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            try await enable(session, nodes[1])
            let parent = try Checkout(at: nodes[0].file("Docs/Workspace"))
            let child = try Checkout(at: parent.url.appending(path: "storefront"))
            let other = try Checkout(at: nodes[1].file("Docs/Workspace/storefront"))
            let before = try await other.peer.inspect()
            try parent.registerChild("storefront", at: child.git("rev-parse", "HEAD"))
            let destination = Checkout(existing: nodes[1].file("Docs/Workspace"))
            try await scan(nodes, session, paths: ["Workspace", "Workspace/storefront"])
            try await eventually("all working files arrive before Git creation") {
                destination.file.text == parent.file.text &&
                    destination.url.appending(path: ".gitmodules").text == parent.url.appending(path: ".gitmodules").text
            }
            let store = SessionStore(file: directory.appending(path: "memory.json"))
            try await eventually("discovery verifies both checkouts after the new .git triggers a rescan") {
                await session.runDueHandoffs(discover: true)
                return store.load().gitHandoffs.map(\.handoff.path).sorted() == ["Workspace", "Workspace/storefront"]
            }
            try #require(destination.url.appending(path: ".git").exists)
            #expect(try destination.git("rev-parse", "HEAD") == parent.git("rev-parse", "HEAD"))
            #expect(try await other.peer.inspect() == before)
        }
    }

    @Test func automaticHandoffFollowsANewSubmoduleRegistrationThenWaitsForDivergedChild() async throws {
        try await withWorkspace(registered: false) { session, nodes, a, b, parent, child, store in
            let x = Checkout(existing: a.url.appending(path: "storefront"))
            let y = Checkout(existing: b.url.appending(path: "storefront"))
            let before = try await y.peer.inspect()
            let index = y.url.appending(path: ".git/index")
            let bytes = try Data(contentsOf: index)
            try a.registerChild("storefront", at: before.git.revision.commit)
            let expected = try a.git("rev-parse", "HEAD")
            try await nodes[0].client.scan("docs")
            try await eventually("Syncthing delivers the manifest independently of Git") {
                b.url.appending(path: ".gitmodules").text == a.url.appending(path: ".gitmodules").text
            }
            try await scan(nodes, session, paths: [parent.path, child.path])
            try await eventually("the parent advances automatically after its child is ready") {
                await session.runDueHandoffs()
                return store.load().gitHandoffs.first { $0.handoff == parent }?.baseline.revision.commit == expected
            }
            let status = try #require(await session.gitChecks[parent.id])
            #expect(status.phase == .ready)
            #expect(status.submodules == ["storefront"])
            #expect(status.message.contains("storefront"))
            #expect(await session.gitChecks[child.id]?.phase == .ready)
            #expect(try b.git("rev-parse", "HEAD:storefront") == before.git.revision.commit)
            #expect(try await y.peer.inspect() == before)
            #expect(try Data(contentsOf: index) == bytes)
            #expect(y.file.text == "more work")

            try x.git("commit", "-m", "local changes")
            try y.git("commit", "-m", "different server changes")
            try a.git("commit", "--allow-empty", "-m", "next workspace update")
            try await session.checkAllWhenIdle()
            #expect(await session.gitChecks[child.id]?.phase == .blocked)
            #expect(await session.gitChecks[parent.id]?.phase == .waiting)
            #expect(await session.gitChecks[parent.id]?.message.contains(child.path) == true)
            #expect(await session.gitFailures[parent.id] == nil)
            #expect(try b.git("rev-parse", "HEAD") == expected)
        }
    }

    @Test func discoveryEnrollsExistingSubmoduleFirstAndAnOptOutCancelsPendingParentTransfer() async throws {
        try await withWorkspace(registered: true) { session, _, a, b, parent, child, store in
            #expect(await session.gitChecks[parent.id]?.phase == .ready)
            #expect(await session.gitChecks[child.id]?.phase == .ready)
            let original = try b.git("rev-parse", "HEAD")
            try a.git("commit", "--allow-empty", "-m", "workspace update")
            let gate = ExportGate()
            await session.holdResponse(at: gate, action: "export")
            async let pending: Void = eventually("the parent reaches export after any watcher rescans") {
                if await session.gitChecks[child.id]?.phase != .ready { try await session.checkGitHandoff(child) }
                try await session.checkGitHandoff(parent)
                return await gate.entered
            }
            try await eventually("the parent has prepared the transfer") { await gate.waiting }
            try await session.disableGitHandoff(child)
            await gate.release()
            try await pending
            await session.useLocalTestPeer()
            #expect(try b.git("rev-parse", "HEAD") == original)
            #expect(!b.url.appending(path: ".git/syncbar-backups/pending").exists)
            try await session.checkGitHandoff(parent)
            #expect(await session.gitChecks[parent.id]?.phase == .blocked)
            #expect(await session.gitChecks[parent.id]?.message.contains("own Git Handoff") == true)
            #expect(store.load().gitHandoffs.map(\.handoff) == [parent])
            #expect(try b.git("rev-parse", "HEAD") == original)

            try await session.enableGitHandoff(child)
            #expect(await session.gitFailures[parent.id] == nil)
            try await eventually("the restored enrollment unblocks its parent without a manual repair") {
                await session.runDueHandoffs()
                return await session.gitChecks[parent.id]?.phase == .ready
            }
            #expect(try b.git("rev-parse", "HEAD") == a.git("rev-parse", "HEAD"))
        }
    }

    @Test func temporaryGitLockWaitsButInterruptedTransactionBlocks() async throws {
        try await withPair { session, mac, box, handoff, store in
            let before = store.load().gitHandoffs
            let lock = mac.url.appending(path: ".git/index.lock")
            try lock.write("busy")
            try box.git("commit", "--allow-empty", "-m", "only on the server")
            // A watcher rescan can defer an automatic pass. Wait until the
            // helper has actually seen the lock, not a generic folder wait.
            try await eventually("Git reports the temporary index lock") {
                await session.runDueHandoffs()
                let status = await session.gitChecks[handoff.id]
                return status?.phase == .waiting && status?.message.contains("Git is busy") == true
            }
            #expect(await session.gitFailures[handoff.id] == nil)
            #expect(store.load().gitHandoffs == before)
            #expect(lock.text == "busy")
            try FileManager.default.removeItem(at: lock)
            try await eventually("automatic retry after the lock clears") {
                await session.runDueHandoffs()
                return await session.gitChecks[handoff.id]?.phase == .ready
            }
            #expect(try mac.git("rev-parse", "HEAD") == box.git("rev-parse", "HEAD"))
            let pending = mac.url.appending(path: ".git/syncbar-backups/pending")
            try pending.write("unknown")
            try await session.checkGitHandoff(handoff)
            let status = try #require(await session.gitChecks[handoff.id])
            #expect(status.phase == .blocked)
            #expect(status.message.contains("interrupted"))
            #expect(pending.text == "unknown")
        }
    }

    @Test func unrelatedFolderActivityDoesNotLoseAnAppliedCheckpoint() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            try await box.client.patchOptions(["limitBandwidthInLan": true, "maxSendKbps": 512])
            try await enable(session, box)
            let a = try Checkout(at: mac.file("Docs/Repo")), b = try Checkout(at: box.file("Docs/Repo"))
            try await scan(nodes, session, paths: ["Repo"])
            try await session.checkAllWhenIdle()
            let store = SessionStore(file: directory.appending(path: "memory.json"))
            let record = try #require(store.load().gitHandoffs.first)
            let handoff = record.handoff
            try b.file.write("cart")
            try await box.client.scan("docs")
            try await eventually("cart file arrives") {
                a.file.text == "cart"
            }
            try await scan(nodes, session, paths: ["Repo"])
            try b.git("add", "file")
            let gate = ExportGate()
            await session.holdResponse(at: gate, action: "apply")
            async let task: Void = session.checkGitHandoff(handoff)
            try await eventually("SyncBar applied staging to Mac", within: 9) { await gate.waiting }
            #expect(try a.git("show", ":file") == "cart")
            let outside = box.file("Docs/output/unrelated")
            var bytes = Data()
            for n in 1...24 { bytes.append(Data(repeating: UInt8(n), count: 128 * 1024)) }
            try FileManager.default.createDirectory(at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: outside)
            try await box.client.scan("docs")
            try await eventually("unrelated delivery pending", within: 6) {
                try await mac.client.folderStatus("docs").needItems > 0
            }
            await gate.release()
            try await task
            let status = try #require(await session.gitChecks[handoff.id])
            // Unrelated activity outside Docs/Repo must not even demote Repo to Waiting,
            // and the applied checkpoint and cleared delivery receipt must survive intact.
            #expect(status.phase == .ready)
            let active = try #require(store.load().gitHandoffs.first)
            #expect(active.baseline.index != record.baseline.index)
            #expect(active.delivery == nil)
            #expect(try await a.peer.inspect().git == active.baseline)
            #expect(!a.url.appending(path: ".git/syncbar-backups/pending").exists)
            try b.git("commit", "-m", "cart")
            await session.useLocalTestPeer()
            try await box.client.patchOptions(["maxSendKbps": 0])
            try await scan(nodes, session, paths: ["Repo"])
            try await session.checkGitHandoff(handoff)
            let result = try #require(await session.gitChecks[handoff.id])
            #expect(result.phase == .ready)
            #expect(try store.load().gitHandoffs.first?.baseline.revision.commit == b.git("rev-parse", "HEAD"))
            #expect(try b.git("rev-parse", "HEAD") == a.git("rev-parse", "HEAD"))
            #expect(try a.git("write-tree") == b.git("rev-parse", "HEAD^{tree}"))
            #expect(try await a.peer.inspect().git.index == b.peer.inspect().git.index)
            #expect(a.file.text == "cart")
            #expect(b.file.text == "cart")
        }
    }

    @Test func verifiesDeliveryWhenSenderCommitsBeforeConfirmation() async throws {
        try await withPair { session, a, b, handoff, store in
            let original = try #require(store.load().gitHandoffs.first)
            try b.git("update-index", "--chmod=+x", "file")
            let gate = ExportGate()
            await session.holdResponse(at: gate, action: "apply")
            async let task: Void = session.checkGitHandoff(handoff)
            try await eventually("staged changes arrived", within: 10) { await gate.waiting }
            let receipt = try #require(store.load().gitHandoffs.first?.delivery)
            let backup = a.url.appending(path: ".git/syncbar-backups/" + receipt.id)
            #expect(backup.appending(path: "delivered").exists)
            let index = a.url.appending(path: ".git/index")
            let bytes = try Data(contentsOf: index)
            try b.git("commit", "-m", "cart")
            await gate.release()
            try await task
            #expect(await session.gitChecks[handoff.id]?.phase == .waiting)
            #expect(store.load().gitHandoffs.first?.baseline == original.baseline)
            #expect(store.load().gitHandoffs.first?.delivery == receipt)
            await session.reloadHandoffs(from: store)
            await session.useLocalTestPeer()
            try await session.checkGitHandoff(handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)
            #expect(store.load().gitHandoffs.first?.delivery == nil)
            #expect(try Data(contentsOf: index) == bytes)
            let tip = try b.git("rev-parse", "HEAD")
            #expect(backup.appending(path: "consumed").text == tip)
            #expect(try a.git("rev-parse", "HEAD") == tip)
            #expect(store.load().gitHandoffs.first?.baseline.revision.commit == tip)
            #expect(a.file.text == "initial")
        }
    }

    @Test func matchingStagingWithNoReceiptNeedsApprovalAndPreservesTheIndex() async throws {
        try await withPair { session, a, b, handoff, store in
            let original = try #require(store.load().gitHandoffs.first)
            for repo in [a, b] { try repo.git("update-index", "--chmod=+x", "file") }
            try a.git("commit", "-m", "cart")
            let index = b.url.appending(path: ".git/index")
            let bytes = try Data(contentsOf: index)
            try await session.checkGitHandoff(handoff)
            let status = try #require(await session.gitChecks[handoff.id])
            #expect(status.phase == .blocked)
            let review = try #require(status.reviews.first)
            #expect(review.kind == .commit)
            #expect(review.destination == .server)
            #expect(try b.git("rev-parse", "HEAD") == original.baseline.revision.commit)
            try await session.resolveGitBranch(review, in: handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)
            #expect(try b.git("rev-parse", "HEAD") == a.git("rev-parse", "HEAD"))
            #expect(try Data(contentsOf: index) == bytes)
            #expect(try b.git("for-each-ref", "--format=%(objectname)", "refs/syncbar/backups") == original.baseline.revision.commit)
            await #expect(throws: ActionError.self) { try await session.resolveGitBranch(review, in: handoff) }
        }
    }

    @Test func inactiveRebaseAllowsOtherUpdatesAndRequiresFreshApproval() async throws {
        try await withPair { session, a, b, handoff, store in
            let original = try #require(store.load().gitHandoffs.first)
            try b.git("switch", "-q", "-c", "reference-picker")
            try b.git("commit", "--allow-empty", "-m", "feature")
            try b.git("switch", "-q", "main")
            try b.git("commit", "--allow-empty", "-m", "base change")
            try await eventually("the feature tip is shared before the rebase") {
                try await session.checkGitHandoff(handoff)
                return await session.gitChecks[handoff.id]?.phase == .ready
            }
            let synced = try #require(store.load().gitHandoffs.first)
            #expect(synced.baseline != original.baseline)
            let before = try b.git("rev-parse", "reference-picker")
            #expect(synced.agreedBranches?["reference-picker"] == before)
            #expect(try a.git("rev-parse", "reference-picker") == before)
            try b.git("rebase", "--quiet", "--keep-empty", "main", "reference-picker")
            let after = try b.git("rev-parse", "reference-picker")
            #expect(after != before)
            try b.git("switch", "-q", "-c", "clip-plan")
            try b.git("commit", "--allow-empty", "-m", "clip-plan")
            try await eventually("the branch switch finishes despite the inactive rebase") {
                try await session.checkGitHandoff(handoff)
                return await session.gitChecks[handoff.id]?.phase == .review
            }
            let first = try #require(await session.gitChecks[handoff.id])
            #expect(first.phase == .review)
            #expect(first.message.contains("reference-picker"))
            #expect(try a.git("rev-parse", "HEAD") == b.git("rev-parse", "HEAD"))
            #expect(try a.git("branch", "--show-current") == "clip-plan")
            #expect(try store.load().gitHandoffs.first?.baseline.revision.commit == b.git("rev-parse", "HEAD"))
            try b.git("commit", "--allow-empty", "-m", "entirely new work")
            try b.git("branch", "new-work")
            let tip = try b.git("rev-parse", "HEAD")
            try await eventually("normal scheduling delivers both the active commit and an unrelated branch") {
                await session.runDueHandoffs()
                return store.load().gitHandoffs.first?.agreedBranches?["new-work"] == tip
            }
            let next = try #require(await session.gitChecks[handoff.id])
            #expect(next.phase == .review)
            #expect(await session.gitFailures[handoff.id] == nil)
            #expect(next.message.contains("reference-picker"))
            #expect(try a.git("rev-parse", "HEAD") == b.git("rev-parse", "HEAD"))
            #expect(try a.git("rev-parse", "new-work") == b.git("rev-parse", "new-work"))
            #expect(try store.load().gitHandoffs.first?.baseline.revision.commit == b.git("rev-parse", "HEAD"))
            #expect(try a.git("rev-parse", "reference-picker") == before)
            #expect(try b.git("rev-parse", "reference-picker") == after)
            let stale = try #require(next.reviews.first)
            #expect(stale.destination == .mac)
            try b.git("branch", "-f", "reference-picker", "HEAD")
            await #expect(throws: ActionError.self) { try await session.resolveGitBranch(stale, in: handoff) }
            #expect(try a.git("rev-parse", "reference-picker") == before)
            try await session.checkGitHandoff(handoff)
            let review = try #require(await session.gitChecks[handoff.id]?.reviews.first)
            #expect(review.kind == .divergent)
            #expect(review.localTip == before)
            #expect(try review.remoteTip == b.git("rev-parse", "HEAD"))
            let index = a.url.appending(path: ".git/index")
            let bytes = try Data(contentsOf: index)
            try await session.resolveGitBranch(review, in: handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)
            #expect(try a.git("rev-parse", "reference-picker") == review.remoteTip)
            #expect(store.load().gitHandoffs.first?.agreedBranches?["reference-picker"] == review.remoteTip)
            #expect(try a.git("for-each-ref", "--format=%(objectname)", "refs/syncbar/backups/*/branches/reference-picker") == before)
            #expect(try Data(contentsOf: index) == bytes)
            #expect(try a.git("branch", "--show-current") == "clip-plan")
        }
    }

    @Test func activityInOneRepoDoesNotDemoteOrBlockUnrelatedRepos() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            try await enable(session, box)
            let activeMac = try Checkout(at: mac.file("Docs/Active"))
            let activeBox = try Checkout(at: box.file("Docs/Active"))
            let quietMac = try Checkout(at: mac.file("Docs/Quiet"))
            let quietBox = try Checkout(at: box.file("Docs/Quiet"))
            try await scan(nodes, session, paths: ["Active", "Quiet"])
            try await session.checkAllWhenIdle()
            let store = SessionStore(file: directory.appending(path: "memory.json"))
            let activeHandoff = try #require(store.load().gitHandoffs.first { $0.handoff.path == "Active" }?.handoff)
            let quietHandoff = try #require(store.load().gitHandoffs.first { $0.handoff.path == "Quiet" }?.handoff)
            #expect(await session.makeSnapshot().gitHandoffs.allSatisfy { $0.phase == .ready })

            // Throttle transfer and write a 4 MiB file inside Docs/Active on box so Syncthing
            // keeps Docs actively syncing for several seconds.
            try await box.client.patchOptions(["limitBandwidthInLan": true, "maxSendKbps": 384])
            var payload = Data()
            for n in 1...32 { payload.append(Data(repeating: UInt8(n), count: 128 * 1024)) }
            let expectedSize = payload.count
            try payload.write(to: activeBox.url.appending(path: "blob.bin"))
            try await box.client.scan("docs")
            try await eventually("Active file is in flight", within: 10) {
                try await mac.client.folderStatus("docs").needItems > 0
            }

            // Quiet must remain Ready during Active's scan/download and still transfer its own commits.
            try quietMac.git("commit", "--allow-empty", "-m", "quiet commit while active syncs")
            let quietTip = try quietMac.git("rev-parse", "HEAD")
            await session.runDueHandoffs()
            let duringSync = await session.makeSnapshot()
            #expect(duringSync.gitHandoffs.first { $0.handoff == quietHandoff }?.phase == .ready)
            #expect(duringSync.gitHandoffs.first { $0.handoff == activeHandoff }?.phase == .waiting)
            #expect(try quietBox.git("rev-parse", "HEAD") == quietTip)

            // Once Active finishes syncing, reactive wakeup brings Active back to Ready automatically
            // without waiting for a 20-second cooldown or manual Check All.
            try await box.client.patchOptions(["maxSendKbps": 0])
            try await eventually("Active file arrives", within: 15) {
                activeMac.url.appending(path: "blob.bin").exists
                    && (try? Data(contentsOf: activeMac.url.appending(path: "blob.bin")).count) == expectedSize
            }
            try await session.wait("Active recovers to Ready automatically after sync settles", within: 15) {
                $0.gitHandoffs.first { $0.handoff == activeHandoff }?.phase == .ready
                    && $0.gitHandoffs.first { $0.handoff == quietHandoff }?.phase == .ready
            }
        }
    }

    @Test func silentBackgroundRefreshKeepsReadyWithoutFlashingChecking() async throws {
        try await withPair { session, _, _, handoff, _ in
            let initial = try #require(await session.makeSnapshot().gitHandoffs.first { $0.handoff == handoff })
            #expect(initial.phase == .ready)
            // Age checkedAt past the 20s background recheck interval while staying well inside the 120s freshness TTL.
            await session.ageHandoffs(by: 25)
            let agedCheckedAt = try #require(await session.gitChecks[handoff.id]?.checkedAt)

            let gate = ExportGate()
            await session.holdResponse(at: gate, action: "inspect", once: true)
            async let refresh: Void = session.checkGitHandoffs()
            try await eventually("background inspect is in flight", within: 10) { await gate.waiting }
            // Even while the background batch inspect is running, the repo stays Ready instead of flashing 0/x.
            let midRefresh = try #require(await session.makeSnapshot().gitHandoffs.first { $0.handoff == handoff })
            #expect(midRefresh.phase == .ready)
            await gate.release()
            await refresh

            try await eventually("background refresh updated checkedAt while remaining Ready", within: 10) {
                guard let current = await session.makeSnapshot().gitHandoffs.first(where: { $0.handoff == handoff }) else { return false }
                return current.phase == .ready && (current.checkedAt ?? .distantPast) > agedCheckedAt
            }
        }
    }

    @Test func pendingIncludeIgnoreFileWaitsWholeShareWithoutLosingAppliedCheckpoint() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            try mac.file("Docs/sync-ignore.txt").write("// shared ignores\n")
            try await mac.client.scan("docs")
            try await eventually("ignore include arrives") { box.file("Docs/sync-ignore.txt").text == "// shared ignores\n" }
            for node in nodes {
                try await node.client.setIgnores("docs", ["#include sync-ignore.txt"])
            }
            try await enable(session, box)
            try await box.client.patchOptions(["limitBandwidthInLan": true, "maxSendKbps": 512])
            let a = try Checkout(at: mac.file("Docs/Repo")), b = try Checkout(at: box.file("Docs/Repo"))
            try await scan(nodes, session, paths: ["Repo"])
            try await session.checkAllWhenIdle()
            let store = SessionStore(file: directory.appending(path: "memory.json"))
            let record = try #require(store.load().gitHandoffs.first)
            let handoff = record.handoff
            try b.file.write("cart")
            try await box.client.scan("docs")
            try await eventually("cart file arrives") { a.file.text == "cart" }
            try await scan(nodes, session, paths: ["Repo"])
            try b.git("add", "file")
            let gate = ExportGate()
            await session.holdResponse(at: gate, action: "apply")
            async let task: Void = session.checkGitHandoff(handoff)
            try await eventually("SyncBar applied staging to Mac", within: 9) { await gate.waiting }
            #expect(try a.git("show", ":file") == "cart")
            // Modify the #include ignore file with 3 MiB of comment padding so it stays pending during authorize().
            var padded = "// shared ignores\n"
            padded += String(repeating: "// " + String(repeating: "x", count: 120) + "\n", count: 25_000)
            try box.file("Docs/sync-ignore.txt").write(padded)
            try await box.client.scan("docs")
            try await eventually("include file delivery pending", within: 8) {
                try await mac.client.folderStatus("docs").needItems > 0
            }
            await gate.release()
            try await task
            // Because sync-ignore.txt is an #include file, post-apply authorize() MUST wait,
            // yet the applied checkpoint must already be persisted with delivery cleared.
            let status = try #require(await session.gitChecks[handoff.id])
            #expect(status.phase == .waiting)
            let active = try #require(store.load().gitHandoffs.first)
            #expect(active.baseline.index != record.baseline.index)
            #expect(active.delivery == nil)
            try b.git("commit", "-m", "cart")
            await session.useLocalTestPeer()
            try await box.client.patchOptions(["maxSendKbps": 0])
            try await scan(nodes, session, paths: ["Repo"])
            try await session.checkGitHandoff(handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)
            #expect(try a.git("rev-parse", "HEAD") == b.git("rev-parse", "HEAD"))
        }
    }

    @Test func senderCommitRightAfterTransferAdvancesBaselineInsteadOfBlocking() async throws {
        try await withPair { session, a, b, handoff, store in
            try b.git("commit", "--allow-empty", "-m", "first server commit")
            let firstTip = try b.git("rev-parse", "HEAD")
            let gate = ExportGate()
            await session.holdResponse(at: gate, action: "apply")
            async let task: Void = session.checkGitHandoff(handoff)
            try await eventually("first commit applied to Mac", within: 10) { await gate.waiting }
            #expect(try a.git("rev-parse", "HEAD") == firstTip)
            // Sender immediately makes a second commit before post-apply pair.read() completes.
            try b.git("commit", "--allow-empty", "-m", "second server commit")
            let secondTip = try b.git("rev-parse", "HEAD")
            await gate.release()
            try await task
            #expect(await session.gitChecks[handoff.id]?.phase == .waiting)
            // Baseline must have advanced to firstTip so the next check fast-forwards automatically instead of blocking.
            #expect(store.load().gitHandoffs.first?.baseline.revision.commit == firstTip)
            await session.useLocalTestPeer()
            try await eventually("second commit fast-forwards automatically without blocking", within: 15) {
                await session.runDueHandoffs()
                return await session.gitChecks[handoff.id]?.phase == .ready
            }
            #expect(try a.git("rev-parse", "HEAD") == secondTip)
            #expect(store.load().gitHandoffs.first?.baseline.revision.commit == secondTip)
        }
    }

    @Test func automaticMergeWaitsByDefaultAndKeepsBothHistoriesFilesAndBackups() async throws {
        try await withPair(independentCommits: true) { session, a, b, handoff, store in
            #expect(await session.makeSnapshot().gitHandoffs.first?.autoMerge == true)
            try await eventually("independent commits start a quiet period") {
                try await session.checkGitHandoff(handoff)
                return await session.gitChecks[handoff.id]?.mergeWait != nil
            }
            let wait = try #require(await session.gitChecks[handoff.id]?.mergeWait)
            #expect(await session.gitChecks[handoff.id]?.phase == .waiting)
            try await session.checkAllWhenIdle()
            try await session.checkGitHandoff(handoff)
            #expect(await session.gitChecks[handoff.id]?.mergeWait == wait)
            #expect(store.load().gitHandoffs.first?.pendingMerge == nil)
            #expect(try a.git("rev-parse", "HEAD") == wait.local.revision.commit)
            #expect(try b.git("rev-parse", "HEAD") == wait.remote.revision.commit)
            await session.elapseMergeWait(handoff)
            try b.git("commit", "--allow-empty", "-m", "more work on the server")
            try await session.checkGitHandoff(handoff)
            let restarted = try #require(await session.gitChecks[handoff.id]?.mergeWait)
            #expect(restarted.deadline > wait.deadline)
            let macTip = try a.git("rev-parse", "HEAD"), serverTip = try b.git("rev-parse", "HEAD")
            let macFile = try fileID(a.file), serverFile = try fileID(b.file)
            try a.git("branch", "release")
            await session.elapseMergeWait(handoff)
            try await eventually("automatic checks merge the independent commits") {
                await session.runDueHandoffs()
                return await session.gitChecks[handoff.id]?.phase == .ready
            }
            let record = try #require(store.load().gitHandoffs.first)
            #expect(record.pendingMerge == nil)
            #expect(record.agreedBranches?["main"] == record.baseline.revision.commit)
            #expect(record.agreedBranches?["release"] == macTip)
            #expect(try fileID(a.file) == macFile)
            #expect(try fileID(b.file) == serverFile)
            for (repo, original) in [(a, macTip), (b, serverTip)] {
                #expect(try repo.git("rev-parse", "HEAD") == record.baseline.revision.commit)
                #expect(try repo.git("show", "-s", "--format=%P", "HEAD") == "\(macTip) \(serverTip)")
                #expect(try repo.git("status", "--porcelain").isEmpty)
                #expect(try repo.git("rev-parse", "release") == macTip)
                let backups = try repo.git("for-each-ref", "--format=%(objectname)", "refs/syncbar/backups")
                #expect(backups.contains(original))
                #expect(try backups.contains(repo.git("rev-parse", "\(original)^{tree}")))
                #expect(repo.file.text == "new layout")
                #expect(repo.url.appending(path: "notes").text == "handoff")
                try repo.git("fsck", "--full", "--no-dangling")
            }
            try await session.checkGitHandoff(handoff)
            #expect(store.load().gitHandoffs.first == record)
            try await session.setGitAutoMerge(handoff, enabled: false)
            #expect(store.load().gitHandoffs.first?.autoMerge == false)
            #expect(await session.makeSnapshot().gitHandoffs.first?.autoMerge == false)
            for repo in [a, b] {
                try repo.file.write("next layout")
                try repo.url.appending(path: "notes").write("next notes")
            }
            try a.git("commit", "-m", "more layout", "--", "file")
            try b.git("commit", "-m", "more notes", "--", "notes")
            try await eventually("opting out restores checkout review") {
                try await session.checkGitHandoff(handoff)
                return await session.gitChecks[handoff.id]?.reviews.first?.kind == .checkout
            }
            #expect(await session.gitChecks[handoff.id]?.mergeWait == nil)
        }
    }

    @Test func overlappingCommitsStayInReviewAfterTheQuietPeriod() async throws {
        try await withPair(independentCommits: true) { session, a, b, handoff, store in
            try b.git("commit", "-m", "same layout on the server", "--", "file")
            let macTip = try a.git("rev-parse", "HEAD"), serverTip = try b.git("rev-parse", "HEAD")
            try await eventually("both commits enter the quiet period") {
                try await session.checkGitHandoff(handoff)
                return await session.gitChecks[handoff.id]?.mergeWait != nil
            }
            await session.elapseMergeWait(handoff)
            for _ in 0..<2 {
                try await session.checkGitHandoff(handoff)
                #expect(await session.gitChecks[handoff.id]?.phase == .blocked)
                #expect(await session.gitChecks[handoff.id]?.reviews.first?.kind == .checkout)
                #expect(store.load().gitHandoffs.first?.pendingMerge == nil)
                #expect(try a.git("rev-parse", "HEAD") == macTip)
                #expect(try b.git("rev-parse", "HEAD") == serverTip)
            }
        }
    }

    @Test(arguments: [false, true])
    func interruptedMergeOnlyResumesOnTheUnchangedSecondDevice(reset: Bool) async throws {
        try await withPair(independentCommits: true) { session, a, b, handoff, store in
            let macTip = try a.git("rev-parse", "HEAD")
            try await eventually("the merge is waiting") {
                try await session.checkGitHandoff(handoff)
                return await session.gitChecks[handoff.id]?.mergeWait != nil
            }
            await session.elapseMergeWait(handoff)
            let gate = ExportGate()
            await session.holdResponse(at: gate, action: "apply", once: true)
            let task = Task { try await session.checkGitHandoff(handoff) }
            try await eventually("the server applied the merge", within: 15) { await gate.waiting }
            task.cancel()
            await gate.release()
            _ = try? await task.value
            let pending = try #require(store.load().gitHandoffs.first?.pendingMerge)
            #expect(try b.git("rev-parse", "HEAD") == pending.result.git.revision.commit)
            #expect(try a.git("rev-parse", "HEAD") == macTip)
            if reset {
                // A deliberate reset can put the old checkpoint back verbatim.
                try a.git("reset", "--soft", "HEAD~1")
                try a.git("reset", "--soft", macTip)
            }
            await session.useLocalTestPeer()
            await session.reloadHandoffs(from: store)
            try await session.checkGitHandoff(handoff)
            if reset {
                #expect(await session.gitChecks[handoff.id]?.phase == .blocked)
                #expect(await session.gitChecks[handoff.id]?.reviews.first?.kind == .checkout)
                #expect(try a.git("rev-parse", "HEAD") == macTip)
            } else {
                #expect(await session.gitChecks[handoff.id]?.phase == .ready)
                #expect(try a.git("rev-parse", "HEAD") == pending.result.git.revision.commit)
                #expect(store.load().gitHandoffs.first?.pendingMerge == nil)
            }
        }
    }

    @Test func blockedActiveCheckoutCanBeResolvedInEitherDirectionWithBackups() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            try await enable(session, box)
            let a = try Checkout(at: mac.file("Docs/Repo")), b = try Checkout(at: box.file("Docs/Repo"))
            try await scan(nodes, session, paths: ["Repo"])
            try await session.checkAllWhenIdle()
            let store = SessionStore(file: directory.appending(path: "memory.json"))
            let handoff = try #require(store.load().gitHandoffs.first?.handoff)

            // Part A: Server is strictly ahead of Mac while both moved past the saved baseline
            // (and server's extra commit tracks a file that is still untracked on Mac).
            try b.git("commit", "--allow-empty", "-m", "shared step")
            let middle = try b.git("rev-parse", "HEAD")
            try a.git("fetch", "-q", "--no-tags", b.url.path, "main")
            try a.git("reset", "--hard", "-q", middle)
            try b.url.appending(path: "handoff.md").write("guide\n")
            try b.git("add", "handoff.md")
            try b.git("commit", "-m", "add guide")
            let aheadTip = try b.git("rev-parse", "HEAD")
            try await box.client.scan("docs")
            try await eventually("guide file arrives on Mac") { a.url.appending(path: "handoff.md").text == "guide\n" }
            try await scan(nodes, session, paths: ["Repo"])

            try await session.checkGitHandoff(handoff)
            let ffStatus = try #require(await session.gitChecks[handoff.id])
            #expect(ffStatus.phase == .blocked)
            let ffReview = try #require(ffStatus.reviews.first)
            #expect(ffReview.kind == .checkout)
            #expect(ffReview.destination == .mac) // recommends fast-forwarding Mac from server
            try await session.resolveGitBranch(ffReview, updating: .mac, in: handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)
            #expect(try a.git("rev-parse", "HEAD") == aheadTip)
            #expect(a.url.appending(path: "handoff.md").text == "guide\n")
            #expect(try a.git("for-each-ref", "--format=%(objectname)", "refs/syncbar/backups").contains(middle))

            // Part B: Truly diverged commits on main — choose "Use This Mac" (.server).
            try a.git("commit", "--allow-empty", "-m", "mac diverged")
            try b.git("commit", "--allow-empty", "-m", "box diverged")
            let macDiv = try a.git("rev-parse", "HEAD"), boxDiv = try b.git("rev-parse", "HEAD")
            try await session.checkGitHandoff(handoff)
            let divStatus = try #require(await session.gitChecks[handoff.id])
            #expect(divStatus.phase == .blocked)
            let divReview = try #require(divStatus.reviews.first)
            #expect(divReview.kind == .checkout)
            #expect(divReview.destination == nil)
            // Changing either side invalidates the preview before applying.
            try a.git("commit", "--allow-empty", "-m", "extra mac commit")
            let macLatest = try a.git("rev-parse", "HEAD")
            await #expect(throws: ActionError.self) {
                try await session.resolveGitBranch(divReview, updating: .server, in: handoff)
            }
            #expect(try b.git("rev-parse", "HEAD") == boxDiv)
            try await session.checkGitHandoff(handoff)
            let freshDiv = try #require(await session.gitChecks[handoff.id]?.reviews.first)
            try await session.resolveGitBranch(freshDiv, updating: .server, in: handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)
            #expect(try b.git("rev-parse", "HEAD") == macLatest)
            #expect(macDiv != macLatest)
            #expect(try b.git("for-each-ref", "--format=%(objectname)", "refs/syncbar/backups").contains(boxDiv))

            // Part C: Both checkouts moved to different branches — choose "Use server" (.mac).
            try a.git("switch", "-q", "-c", "topic-a")
            try a.git("commit", "--allow-empty", "-m", "topic a")
            let topicATip = try a.git("rev-parse", "HEAD")
            try b.git("switch", "-q", "-c", "topic-b")
            try b.git("commit", "--allow-empty", "-m", "topic b")
            let topicBTip = try b.git("rev-parse", "HEAD")
            try await session.checkGitHandoff(handoff)
            let branchStatus = try #require(await session.gitChecks[handoff.id])
            #expect(branchStatus.phase == .blocked)
            let branchReview = try #require(branchStatus.reviews.first)
            #expect(branchReview.kind == .checkout)
            #expect(branchReview.localBranch == "topic-a")
            #expect(branchReview.remoteBranch == "topic-b")
            try await session.resolveGitBranch(branchReview, updating: .mac, in: handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)
            #expect(try a.git("branch", "--show-current") == "topic-b")
            #expect(try a.git("rev-parse", "HEAD") == topicBTip)
            // Mac's topic-a branch is preserved and synced over to box as an inactive branch.
            #expect(try a.git("rev-parse", "topic-a") == topicATip)
            #expect(try b.git("rev-parse", "topic-a") == topicATip)
        }
    }

    @Test func resolvesRewoundDivergedAndDeletedInactiveBranchesViaSession() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            try await enable(session, box)
            let a = try Checkout(at: mac.file("Docs/Repo")), b = try Checkout(at: box.file("Docs/Repo"))
            try a.git("switch", "-q", "-c", "topic")
            try a.git("commit", "--allow-empty", "-m", "topic-1")
            let t1 = try a.git("rev-parse", "HEAD")
            try a.git("commit", "--allow-empty", "-m", "topic-2")
            let t2 = try a.git("rev-parse", "HEAD")
            try a.git("switch", "-q", "main")
            try await scan(nodes, session, paths: ["Repo"])
            try await session.checkAllWhenIdle()
            let store = SessionStore(file: directory.appending(path: "memory.json"))
            let handoff = try #require(store.load().gitHandoffs.first?.handoff)
            try await session.checkGitHandoff(handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)
            #expect(try b.git("rev-parse", "topic") == t2)

            // Part A: Rewind topic on server -> resolve with "Use server" (.mac).
            try b.git("branch", "-f", "topic", t1)
            try await session.checkGitHandoff(handoff)
            let rewindStatus = try #require(await session.gitChecks[handoff.id])
            #expect(rewindStatus.phase == .review)
            let rewindReview = try #require(rewindStatus.reviews.first)
            #expect(rewindReview.kind == .rewound)
            #expect(rewindReview.destination == nil)
            try await session.resolveGitBranch(rewindReview, updating: .mac, in: handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)
            #expect(try a.git("rev-parse", "topic") == t1)
            #expect(try a.git("for-each-ref", "--format=%(objectname)", "refs/syncbar/backups/*/branches/topic").contains(t2))

            // Part B: Both sides diverge on topic -> resolve with "Use This Mac" (.server).
            try a.git("switch", "-q", "topic")
            try a.git("commit", "--allow-empty", "-m", "mac-div")
            let macDiv = try a.git("rev-parse", "HEAD")
            try a.git("switch", "-q", "main")
            try b.git("switch", "-q", "topic")
            try b.git("commit", "--allow-empty", "-m", "box-div")
            let boxDiv = try b.git("rev-parse", "HEAD")
            try b.git("switch", "-q", "main")
            try await session.checkGitHandoff(handoff)
            let divStatus = try #require(await session.gitChecks[handoff.id])
            #expect(divStatus.phase == .review)
            let divReview = try #require(divStatus.reviews.first)
            #expect(divReview.kind == .divergent)
            #expect(divReview.destination == nil)
            try await session.resolveGitBranch(divReview, updating: .server, in: handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)
            #expect(try b.git("rev-parse", "topic") == macDiv)
            #expect(try b.git("for-each-ref", "--format=%(objectname)", "refs/syncbar/backups/*/branches/topic").contains(boxDiv))

            // Part C: Delete topic on Mac -> Restore first, then Delete on server.
            try a.git("branch", "-D", "topic")
            try await session.checkGitHandoff(handoff)
            let delStatus1 = try #require(await session.gitChecks[handoff.id])
            #expect(delStatus1.phase == .review)
            let delReview1 = try #require(delStatus1.reviews.first)
            #expect(delReview1.kind == .deleted)
            #expect(delReview1.destination == .server)
            // Restore onto Mac (updating: .mac)
            try await session.resolveGitBranch(delReview1, updating: .mac, in: handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)
            #expect(try a.git("rev-parse", "topic") == macDiv)

            // Delete on Mac again -> Delete on server (updating: .server)
            try a.git("branch", "-D", "topic")
            try await session.checkGitHandoff(handoff)
            let delReview2 = try #require(await session.gitChecks[handoff.id]?.reviews.first)
            #expect(delReview2.kind == .deleted)
            try await session.resolveGitBranch(delReview2, updating: .server, in: handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)
            #expect(try b.git("for-each-ref", "--format=%(refname)", "refs/heads/topic").isEmpty)
            #expect(try b.git("for-each-ref", "--format=%(objectname)", "refs/syncbar/backups/*/branches/topic").contains(macDiv))
            #expect(store.load().gitHandoffs.first?.agreedBranches?["topic"] == nil)
        }
    }

    @Test func recoversStagingDeliveryAfterBackupPruningAndMultipleSubsequentCommits() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            try await enable(session, box)
            let a = try Checkout(at: mac.file("Docs/Repo")), b = try Checkout(at: box.file("Docs/Repo"))
            try await scan(nodes, session, paths: ["Repo"])
            try await session.checkAllWhenIdle()
            let store = SessionStore(file: directory.appending(path: "memory.json"))
            let handoff = try #require(store.load().gitHandoffs.first?.handoff)

            // Seed 26 old packed backup groups on Mac so staging apply triggers prune_backups rewriting packed-refs.
            let head = try a.git("rev-parse", "HEAD")
            let backupsDir = a.url.appending(path: ".git/syncbar-backups")
            try FileManager.default.createDirectory(at: backupsDir, withIntermediateDirectories: true)
            let oldDate = Date.now.addingTimeInterval(-7200)
            for i in 0..<26 {
                let bid = String(format: "%08x%024x", 0x65a00000 + i, i + 1)
                let dir = backupsDir.appending(path: bid)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let stateFile = dir.appending(path: "state.json")
                try Data("{}".utf8).write(to: stateFile)
                let itemDate = oldDate.addingTimeInterval(Double(i))
                try FileManager.default.setAttributes([.modificationDate: itemDate], ofItemAtPath: stateFile.path)
                try FileManager.default.setAttributes([.modificationDate: itemDate], ofItemAtPath: dir.path)
                try a.git("update-ref", "refs/syncbar/backups/\(bid)/head", head)
            }
            try a.git("pack-refs", "--all")

            // Server stages a change; SyncBar delivers it to Mac while we pause before post-apply confirmation.
            try b.git("update-index", "--chmod=+x", "file")
            let gate = ExportGate()
            await session.holdResponse(at: gate, action: "apply")
            async let task: Void = session.checkGitHandoff(handoff)
            try await eventually("staging applied to Mac", within: 10) { await gate.waiting }
            let receipt = try #require(store.load().gitHandoffs.first?.delivery)

            // Before confirmation: server commits twice with a new file, AND Mac runs `git status`
            // refreshing `.git/index` after a mtime bump on `file`.
            try b.git("commit", "-m", "commit 1")
            try b.url.appending(path: "extra.txt").write("after two commits")
            try b.git("add", "extra.txt")
            try b.git("commit", "-m", "commit 2")
            let finalTip = try b.git("rev-parse", "HEAD")
            try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-60)], ofItemAtPath: a.file.path)
            _ = try a.git("status")

            await gate.release()
            try await task
            #expect(await session.gitChecks[handoff.id]?.phase == .waiting)
            #expect(store.load().gitHandoffs.first?.delivery == receipt)

            // Let Syncthing deliver the new working file, then recheck: SyncBar must auto-recover to Ready.
            try await box.client.scan("docs")
            try await eventually("new working file arrives on Mac") { a.url.appending(path: "extra.txt").text == "after two commits" }
            try await scan(nodes, session, paths: ["Repo"])
            await session.reloadHandoffs(from: store)
            await session.useLocalTestPeer()
            try await session.checkGitHandoff(handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)
            #expect(try a.git("rev-parse", "HEAD") == finalTip)
            #expect(store.load().gitHandoffs.first?.delivery == nil)
            #expect(store.load().gitHandoffs.first?.baseline.revision.commit == finalTip)
            #expect(backupsDir.appending(path: receipt.id).appending(path: "consumed").text == finalTip)
        }
    }

    @Test func automaticallyDeletesMergedInactiveBranchesInSessionWhileHoldingUnmergedForReview() async throws {
        try await withPair { session, a, b, handoff, store in
            // Create two merged branches and one unmerged branch, then sync them to both devices.
            try a.git("branch", "t3/one")
            try a.git("branch", "t3/two")
            try a.git("switch", "-q", "-c", "wip/unmerged")
            try a.git("commit", "--allow-empty", "-m", "keep unmerged")
            let unmergedTip = try a.git("rev-parse", "HEAD")
            try a.git("switch", "-q", "main")
            try await session.checkGitHandoff(handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)
            #expect(try b.git("rev-parse", "t3/one") == a.git("rev-parse", "t3/one"))
            #expect(try b.git("rev-parse", "wip/unmerged") == unmergedTip)

            // Delete all three on Mac: merged ones auto-delete on box, unmerged stays in Review.
            try a.git("branch", "-d", "t3/one")
            try a.git("branch", "-d", "t3/two")
            try a.git("branch", "-D", "wip/unmerged")
            try await session.checkGitHandoff(handoff)
            let status = try #require(await session.gitChecks[handoff.id])
            #expect(status.phase == .review)
            #expect(status.reviews.map(\.name) == ["wip/unmerged"])
            #expect(try b.git("for-each-ref", "--format=%(refname)", "refs/heads/t3/one").isEmpty)
            #expect(try b.git("for-each-ref", "--format=%(refname)", "refs/heads/t3/two").isEmpty)
            #expect(try b.git("rev-parse", "wip/unmerged") == unmergedTip)
            let agreed = try #require(store.load().gitHandoffs.first?.agreedBranches)
            #expect(agreed["t3/one"] == nil)
            #expect(agreed["t3/two"] == nil)
            #expect(agreed["wip/unmerged"] == unmergedTip)

            // Delete another merged branch after resolving unmerged -> reaches Ready directly.
            let review = try #require(status.reviews.first)
            try await session.resolveGitBranch(review, updating: .server, in: handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)
            try b.git("branch", "cleanup-me")
            try await session.checkGitHandoff(handoff)
            #expect(try a.git("rev-parse", "cleanup-me") == b.git("rev-parse", "cleanup-me"))
            try b.git("branch", "-d", "cleanup-me")
            try await session.checkGitHandoff(handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)
            #expect(try a.git("for-each-ref", "--format=%(refname)", "refs/heads/cleanup-me").isEmpty)
        }
    }

    @Test func fileMismatchMessageIdentifiesDifferingFileAndBackoffIsCappedAndResetOnDiskChange() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            try await enable(session, box)
            let a = try Checkout(at: mac.file("Docs/Repo")), b = try Checkout(at: box.file("Docs/Repo"))
            // Track a file in Git whose working copy is excluded by Syncthing so contents diverge.
            try a.url.appending(path: "secret.env").write("v1")
            try a.git("add", "secret.env")
            try a.git("commit", "-m", "track env")
            try b.url.appending(path: "secret.env").write("v1")
            try b.git("fetch", "-q", "--no-tags", a.url.path, "main")
            try b.git("reset", "--hard", "-q", try a.git("rev-parse", "HEAD"))
            try await scan(nodes, session, paths: ["Repo"])
            try await session.checkAllWhenIdle()
            let store = SessionStore(file: directory.appending(path: "memory.json"))
            let handoff = try #require(store.load().gitHandoffs.first?.handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)

            for node in nodes {
                try await node.client.setIgnores("docs", [".git", "/Repo/secret.env"])
            }
            try a.url.appending(path: "secret.env").write("mac-value")
            try b.url.appending(path: "secret.env").write("box-value")
            try await scan(nodes, session, paths: ["Repo"])
            try await session.checkGitHandoff(handoff)
            let status = try #require(await session.gitChecks[handoff.id])
            #expect(status.phase == .waiting)
            #expect(status.message.contains("secret.env (contents differ)"))

            // Verify backoff cap <= 300s after repeated failures.
            for _ in 0..<8 {
                await session.deferGitRetry(handoff)
            }
            let failure = try #require(await session.gitFailures[handoff.id])
            #expect(failure.retry.timeIntervalSinceNow <= 305)
            #expect(failure.retry.timeIntervalSinceNow > 240)

            // Verify a disk change inside the repo clamps long failure backoff to <= 15s (preserving failure count).
            try a.file.write("trigger disk event")
            try await mac.client.scan("docs")
            try await eventually("disk change clamps failure backoff", within: 10) {
                guard let current = await session.gitFailures[handoff.id] else { return true }
                return current.retry.timeIntervalSinceNow <= 16 && current.count == failure.count
            }
        }
    }

    @Test func resolvesOccupiedWorktreeReviewsWithDetachAndRemoveWhileBlockingDirtyWorktrees() async throws {
        try await withPair { session, a, b, handoff, _ in
            // 1. Unmerged branch held by a clean worktree on box -> Detach & Delete.
            try a.git("switch", "-q", "-c", "wip/detach-del")
            try a.url.appending(path: "d1.txt").write("d1\n")
            try a.git("add", "d1.txt")
            try a.git("commit", "-m", "d1")
            let d1Tip = try a.git("rev-parse", "HEAD")

            // 2. Unmerged branch held by a clean worktree on box (with ignored artifact) -> Remove Worktree & Delete.
            try a.git("switch", "-q", "-c", "wip/remove-del", "main")
            try a.url.appending(path: ".gitignore").write("dist/\n")
            try a.url.appending(path: "d2.txt").write("d2\n")
            try a.git("add", ".gitignore", "d2.txt")
            try a.git("commit", "-m", "d2")
            let d2Tip = try a.git("rev-parse", "HEAD")

            // 3. Unmerged branch held by a dirty worktree on box -> detach & remove both rejected.
            try a.git("switch", "-q", "-c", "wip/dirty-del", "main")
            try a.url.appending(path: "d3.txt").write("d3\n")
            try a.git("add", "d3.txt")
            try a.git("commit", "-m", "d3")

            // 4. Divergent branch held by a clean worktree on box -> Detach & Use This Mac.
            try a.git("switch", "-q", "-c", "wip/div-wt", "main")
            try a.url.appending(path: "div.txt").write("base\n")
            try a.git("add", "div.txt")
            try a.git("commit", "-m", "div base")
            try a.git("switch", "-q", "main")

            try await session.checkGitHandoff(handoff)
            #expect(await session.gitChecks[handoff.id]?.phase == .ready)

            let wt1 = b.url.deletingLastPathComponent().appending(path: "wt-detach-del")
            let wt2 = b.url.deletingLastPathComponent().appending(path: "wt-remove-del")
            let wt3 = b.url.deletingLastPathComponent().appending(path: "wt-dirty-del")
            let wt4 = b.url.deletingLastPathComponent().appending(path: "wt-div-wt")
            try b.git("worktree", "add", "-q", wt1.path, "wip/detach-del")
            try b.git("worktree", "add", "-q", wt2.path, "wip/remove-del")
            try FileManager.default.createDirectory(at: wt2.appending(path: "dist"), withIntermediateDirectories: true)
            try wt2.appending(path: "dist/out.js").write("ignored build artifact")
            try b.git("worktree", "add", "-q", wt3.path, "wip/dirty-del")
            try wt3.appending(path: "d3.txt").write("dirty edit\n")
            try b.git("worktree", "add", "-q", wt4.path, "wip/div-wt")

            // Delete 1, 2, 3 on Mac and diverge 4 on Mac + box.
            try a.git("branch", "-D", "wip/detach-del", "wip/remove-del", "wip/dirty-del")
            try a.git("switch", "-q", "wip/div-wt")
            try a.url.appending(path: "div.txt").write("mac version\n")
            try a.git("add", "div.txt")
            try a.git("commit", "-m", "mac div")
            let macDivTip = try a.git("rev-parse", "HEAD")
            try a.git("switch", "-q", "main")

            try wt4.appending(path: "div.txt").write("box version\n")
            try b.git("-C", wt4.path, "add", "div.txt")
            try b.git("-C", wt4.path, "commit", "-m", "box div")
            let boxDivTip = try b.git("-C", wt4.path, "rev-parse", "HEAD")

            try await session.checkGitHandoff(handoff)
            let initial = try #require(await session.gitChecks[handoff.id])
            #expect(initial.phase == .review)

            // Resolve 1: Detach & Delete keeps wt1 detached at d1Tip and deletes branch with backup.
            let r1 = try #require(initial.reviews.first { $0.name == "wip/detach-del" })
            #expect(r1.canDetachWorktree(on: .server))
            #expect(r1.canRemoveWorktree(on: .server))
            try await session.resolveGitBranch(r1, updating: .server, worktree: .detach, in: handoff)
            #expect(try b.git("for-each-ref", "--format=%(refname)", "refs/heads/wip/detach-del").isEmpty)
            #expect(try b.git("-C", wt1.path, "rev-parse", "HEAD") == d1Tip)
            #expect(try b.git("-C", wt1.path, "status", "--porcelain").isEmpty)
            #expect(FileManager.default.fileExists(atPath: wt1.path))

            // Resolve 2: Remove Worktree & Delete removes wt2 (including ignored dist/) and deletes branch with backup.
            let after1 = try #require(await session.gitChecks[handoff.id])
            let r2 = try #require(after1.reviews.first { $0.name == "wip/remove-del" })
            try await session.resolveGitBranch(r2, updating: .server, worktree: .remove, in: handoff)
            #expect(try b.git("for-each-ref", "--format=%(refname)", "refs/heads/wip/remove-del").isEmpty)
            #expect(!FileManager.default.fileExists(atPath: wt2.path))
            #expect(try b.git("for-each-ref", "--format=%(objectname)", "refs/syncbar/backups/*/branches/wip/remove-del").contains(d2Tip))

            // Resolve 3: Dirty worktree rejects both detach and remove.
            let after2 = try #require(await session.gitChecks[handoff.id])
            let r3 = try #require(after2.reviews.first { $0.name == "wip/dirty-del" })
            #expect(r3.remoteWorktree?.state == .dirty)
            #expect(!r3.canDetachWorktree(on: .server))
            #expect(!r3.canRemoveWorktree(on: .server))
            await #expect(throws: ActionError.self) {
                try await session.resolveGitBranch(r3, updating: .server, worktree: .detach, in: handoff)
            }
            await #expect(throws: ActionError.self) {
                try await session.resolveGitBranch(r3, updating: .server, worktree: .remove, in: handoff)
            }
            #expect(wt3.appending(path: "d3.txt").text == "dirty edit\n")

            // Resolve 4: Divergent branch held by clean wt4 -> Detach & Use This Mac.
            let r4 = try #require(after2.reviews.first { $0.name == "wip/div-wt" })
            #expect(r4.kind == .divergent)
            #expect(r4.canDetachWorktree(on: .server))
            try await session.resolveGitBranch(r4, updating: .server, worktree: .detach, in: handoff)
            #expect(try b.git("rev-parse", "wip/div-wt") == macDivTip)
            #expect(try b.git("-C", wt4.path, "rev-parse", "HEAD") == boxDivTip)
            #expect(try b.git("-C", wt4.path, "status", "--porcelain").isEmpty)
            #expect(try b.git("for-each-ref", "--format=%(objectname)", "refs/syncbar/backups/*/branches/wip/div-wt").contains(boxDivTip))

            try b.git("worktree", "remove", "--force", wt1.path)
            try b.git("worktree", "remove", "--force", wt3.path)
            try b.git("worktree", "remove", "--force", wt4.path)
        }
    }
}
