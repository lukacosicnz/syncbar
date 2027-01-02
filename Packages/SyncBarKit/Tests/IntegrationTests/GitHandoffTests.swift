import CryptoKit
import Foundation
import Security
import ServerSetup
import Synchronization
import Testing
@testable import SyncCore

struct Checkout: Sendable {
    let url: URL
    var peer: GitHandoffPeer { GitHandoffPeer(root: url.path, path: "") }
    var file: URL { url.appending(path: "file") }

    init(existing url: URL) {
        self.url = url.resolvingSymlinksInPath()
    }

    init(at url: URL, unborn: Bool = false) throws {
        self.init(existing: url)
        try file.write("initial")
        try git("init", "-b", "main")
        if unborn { return }
        try git("add", "file")
        try git("commit", "-m", "initial")
    }

    @discardableResult
    func git(_ arguments: String...) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.currentDirectoryURL = url
        process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                               "GIT_AUTHOR_DATE": "2025-01-01T00:00:00Z", "GIT_COMMITTER_DATE": "2025-01-01T00:00:00Z"]
        process.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "user.email=test@example.org", "-c", "user.name=Test"] + arguments
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
    }
}

struct GitHandoffTests {
    @Test func onlyOneChangeFromTheRecordedCommonStateCanTransfer() throws {
        let access = GitHandoffAccess(target: SSHTarget(destination: "box"), localRoot: "/here", remoteRoot: "/there")
        let handoff = GitHandoff(folderID: "docs", serverID: DemoScenario.serverID, path: "Repo")
        let branch = GitHandoffStatus.Revision(branch: "main", commit: "first")
        let common = GitCheckpoint(revision: branch, index: "previous")
        let record = GitHandoffRecord(handoff: handoff, access: access, localIdentity: "mac", remoteIdentity: "box", baseline: common)
        let mac = GitCheckout(identity: "mac", git: common, files: "same")
        let box = GitCheckout(identity: "box", git: common, files: "same")
        let a = GitCheckout(identity: "mac", git: GitCheckpoint(revision: branch, index: "a"), files: "same")
        let b = GitCheckout(identity: "box", git: GitCheckpoint(revision: branch, index: "b"), files: "same")
        let different = GitCheckout(identity: "mac", git: a.git, files: "different")
        let replacement = GitCheckout(identity: "box-new", git: common, files: "same")
        typealias Pair = GitHandoffPair.State
        #expect(try Pair(local: mac, remote: box).plan(since: record) == .ready)
        #expect(try Pair(local: a, remote: box).plan(since: record) == .send)
        #expect(try Pair(local: mac, remote: b).plan(since: record) == .receive)
        #expect(try Pair(local: different, remote: box).plan(since: record) == .waiting)
        #expect(throws: ActionError.self) { try Pair(local: a, remote: b).plan(since: record) }
        #expect(throws: ActionError.self) { try Pair(local: a, remote: replacement).plan(since: record) }
        #expect(throws: ActionError.self) { try Pair(local: different, remote: box).common() }
    }

    /// Optional smoke test against a trusted SSH host. Only the new temporary fixture is touched.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SYNCBAR_TEST_GIT_SSH"] != nil))
    func transfersOverSSHInBothDirections() async throws {
        let target = SSHTarget(destination: try #require(ProcessInfo.processInfo.environment["SYNCBAR_TEST_GIT_SSH"]))
        let token = UUID().uuidString
        func fixture(_ action: String) async throws -> String {
            let script = #"""
            import json, os, shutil, subprocess, sys, tempfile, uuid
            from pathlib import Path
            action, token = json.load(sys.stdin)
            root = Path(tempfile.gettempdir()).resolve() / ("syncbar-test-" + str(uuid.UUID(token)))
            env = dict(PATH="/usr/bin:/bin", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null",
                       GIT_AUTHOR_DATE="2025-01-01T00:00:00Z", GIT_COMMITTER_DATE="2025-01-01T00:00:00Z")
            def git(*args):
                subprocess.run(["/usr/bin/git","-c","core.hooksPath=/dev/null","-c","user.email=test@example.org",
                                "-c","user.name=Test", *args], cwd=root, env=env, check=True, stdout=subprocess.DEVNULL)
            if action == "init":
                root.mkdir(mode=0o700)
                (root / "file").write_text("initial")
                git("init","-b","main")
                git("add","file")
                git("commit","-m","initial")
                (root / ".git" / "test-token").write_text(token)
                print(root)
            else:
                if root.is_symlink() or (root / ".git" / "test-token").read_text() != token:
                    sys.exit(1)
                if action == "commit":
                    git("commit","-m","server")
                if action == "notes":
                    (root / "file").write_text("layout")
                    (root / "notes").write_text("handoff")
                    git("add", "notes")
                    git("commit", "-m", "notes")
                if action == "cleanup":
                    shutil.rmtree(root)
                print("done")
            """#
            let output = try await GitHandoffTransport.run(script: script, request: JSONEncoder().encode([action, token]), on: target)
            return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        try await withPair { mac, _ in
            let remote = GitHandoffPeer(root: try await fixture("init"), path: "", target: target)
            do {
                let initial = try await remote.inspect(preflight: true)
                #expect(try await mac.peer.inspect().git == initial.git)
                try mac.file.write("staged only")
                try mac.git("add", "file")
                try mac.file.write("initial")
                let staged = try await mac.peer.inspect()
                try await mac.peer.transfer(staged, to: remote, expecting: initial) {}
                _ = try await fixture("commit")
                let committed = try await remote.inspect()
                try await remote.transfer(committed, to: mac.peer, expecting: staged) {}
                #expect(try mac.git("show", "HEAD:file") == "staged only")
                #expect(mac.file.text == "initial")
                #expect(try await remote.inspect(preflight: true) == committed)
                // Exercise receipt verification and consumption on a different
                // filesystem, with unstaged working bytes on both devices.
                try mac.git("update-index", "--chmod=+x", "file")
                let changes = try await mac.peer.inspect()
                let receipt = try #require(GitStageDelivery(fromMac: true, before: committed.git, staged: changes.git))
                let received = try await mac.peer.transfer(changes, to: remote, expecting: committed,
                                                           baseline: committed.git, operation: .stage(token: receipt.id)) {}
                try mac.git("commit", "-m", "executable")
                let latest = try await mac.peer.inspect()
                #expect(try await remote.confirms(receipt, at: received, from: latest))
                try await mac.peer.transfer(latest, to: remote, expecting: received, operation: .advance(delivery: receipt)) {}
                #expect(try await remote.inspect(preflight: true).git == latest.git)
                // Git on each platform must independently produce the same merge.
                let access = GitHandoffAccess(target: target, localRoot: mac.url.path, remoteRoot: remote.root)
                let pair = GitHandoffPair(access, path: "", run: GitHandoffTransport.run)
                let record = try mergeRecord(await pair.read())
                try mac.file.write("layout")
                try mac.url.appending(path: "notes").write("handoff")
                try mac.git("commit", "-am", "layout")
                _ = try await fixture("notes")
                let split = try await pair.read()
                let pending = try #require(try await mergeAfterWaiting(pair, split, since: record))
                _ = try await remote.applyMerge(pending.result, to: split.remote)
                _ = try await mac.peer.applyMerge(pending.result, to: split.local, stamp: pending.localStamp)
                #expect(try await pair.read(preflight: true).common() == pending.result.git)
                try mac.git("fsck", "--full", "--no-dangling")
            } catch {
                _ = try await fixture("cleanup")
                throw error
            }
            _ = try await fixture("cleanup")
        }
    }

    private func withPair(_ test: (Checkout, Checkout) async throws -> Void) async throws {
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try await test(Checkout(at: temp.appending(path: "mac")), Checkout(at: temp.appending(path: "box")))
    }

    private func localPair(_ a: Checkout, _ b: Checkout) -> GitHandoffPair {
        let access = GitHandoffAccess(target: SSHTarget(destination: "box"), localRoot: a.url.path, remoteRoot: b.url.path)
        return GitHandoffPair(access, path: "", run: { script, request, _, timeout in
            try await GitHandoffTransport.run(script: script, request: request, on: nil, timeout: timeout)
        }, runStream: { script, request, _, receiver, _, timeout in
            try await GitHandoffTransport.stream(script: script, senderRequest: request, from: nil,
                                                 makeReceiverRequest: receiver, to: nil, idleTimeout: timeout)
        })
    }

    private func mergeRecord(_ initial: GitHandoffPair.State) throws -> GitHandoffRecord {
        let access = GitHandoffAccess(target: SSHTarget(destination: "box"), localRoot: "/here", remoteRoot: "/there")
        return GitHandoffRecord(handoff: GitHandoff(folderID: "docs", serverID: DemoScenario.serverID, path: "Repo"),
                                access: access, localIdentity: initial.local.identity, remoteIdentity: initial.remote.identity,
                                baseline: try initial.common(), agreedBranches: initial.agreements())
    }

    private func mergeAfterWaiting(_ pair: GitHandoffPair, _ state: GitHandoffPair.State,
                                   since record: GitHandoffRecord) async throws -> GitPendingMerge? {
        do {
            return try await pair.prepareMerge(state, since: record) {
                Issue.record("Objects must not transfer before the quiet period")
            }
        } catch var wait as GitMergeWait {
            wait.deadline -= .seconds(301)
            return try await pair.prepareMerge(state, since: record, after: wait) {}
        }
    }

    @Test func fiveQuietMinutesAreRequiredAfterChangesOnEitherDevice() async throws {
        try await withPair { a, b in
            let pair = localPair(a, b)
            let original = try await pair.read()
            let start = ContinuousClock.now
            let wait = try #require(throws: GitMergeWait.self) {
                try GitMergeWait.check(original, localFiles: "a", remoteFiles: "b", previous: nil, now: start)
            }
            #expect(wait.deadline == start + .seconds(300))
            let early = try #require(throws: GitMergeWait.self) {
                try GitMergeWait.check(original, localFiles: "a", remoteFiles: "b", previous: wait, now: start + .seconds(299))
            }
            #expect(early == wait)
            try GitMergeWait.check(original, localFiles: "a", remoteFiles: "b", previous: wait, now: wait.deadline)
            func checkRestart(_ pair: GitHandoffPair.State, local: String = "a", remote: String = "b") throws {
                let restarted = try #require(throws: GitMergeWait.self) {
                    try GitMergeWait.check(pair, localFiles: local, remoteFiles: remote, previous: wait, now: wait.deadline)
                }
                #expect(restarted.deadline == wait.deadline + .seconds(300))
            }
            try checkRestart(original, local: "rewrite")
            try checkRestart(original, remote: "rewrite")
            try a.git("commit", "--allow-empty", "-m", "mac moved")
            try b.git("commit", "--allow-empty", "-m", "box moved")
            let moved = try await pair.read()
            try checkRestart(.init(local: moved.local, remote: original.remote))
            try checkRestart(.init(local: original.local, remote: moved.remote))
        }
    }

    @Test func preparesIdenticalMergeFromNewerForkWithoutTouchingEitherCheckout() async throws {
        try await withPair { a, b in
            let pair = localPair(a, b)
            let record = try mergeRecord(await pair.read())
            for repo in [a, b] {
                try repo.git("commit", "--allow-empty", "-m", "shared but not yet recorded")
                try repo.file.write("new layout")
                try repo.url.appending(path: "notes").write("handoff")
            }
            try a.git("commit", "-am", "layout")
            try b.git("add", "notes")
            try b.git("commit", "-m", "notes")
            let before = try await pair.read()
            #expect(try before.plan(since: record) == .tryMerge)
            let pending = try #require(try await mergeAfterWaiting(pair, before, since: record))
            #expect(try await pair.read() == before)
            for repo in [a, b] {
                let commit = pending.result.git.revision.commit
                #expect(try repo.git("show", "-s", "--format=%P", commit) ==
                        "\(before.local.git.revision.commit) \(before.remote.git.revision.commit)")
                #expect(try repo.git("show", "-s", "--format=%an", commit) == "SyncBar")
                #expect(try repo.git("show", "\(commit):file") == "new layout")
                #expect(try repo.git("show", "\(commit):notes") == "handoff")
                #expect(try repo.git("for-each-ref", "refs/syncbar/backups").isEmpty)
            }
            try b.git("add", "file")
            await #expect(throws: ActionError.self) {
                try await pair.remote.applyMerge(pending.result, to: before.remote)
            }
            #expect(try b.git("show", ":file") == "new layout")
            #expect(try b.git("rev-parse", "HEAD") == before.remote.git.revision.commit)
        }
    }

    @Test func declinesMergesWithUncommittedWorkEvenWhenSavedFilesMatch() async throws {
        try await withPair { a, b in
            let pair = localPair(a, b)
            let record = try mergeRecord(await pair.read())
            for repo in [a, b] {
                try repo.file.write("layout")
                try repo.url.appending(path: "notes").write("handoff")
            }
            try a.git("commit", "-am", "layout")
            try b.git("add", "notes")
            try b.git("commit", "-m", "notes")
            func decline() async throws {
                let before = try await pair.read()
                #expect(before.local.files == before.remote.files)
                #expect(try await mergeAfterWaiting(pair, before, since: record) == nil)
                #expect(try await pair.read() == before)
            }
            try a.git("add", "-N", "notes")
            try await decline()
            try a.git("reset", "-q", "HEAD", "--", "notes")
            try b.file.write("staged only")
            try b.git("add", "file")
            try b.file.write("layout")
            try await decline()
            try b.git("reset", "-q", "HEAD", "--", "file")
            for repo in [a, b] { try repo.file.write("same unstaged edit") }
            try await decline()
            for repo in [a, b] {
                try repo.file.write("layout")
                try repo.url.appending(path: "extra").write("untracked")
            }
            try await decline()
            for repo in [a, b] {
                try FileManager.default.removeItem(at: repo.url.appending(path: "extra"))
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repo.file.path)
            }
            try await decline()
            for repo in [a, b] { try FileManager.default.removeItem(at: repo.file) }
            try await decline()
        }
    }

    @Test func declinesOverlapsRewritesAndUnconfirmedFastForwards() async throws {
        try await withPair { a, b in
            let pair = localPair(a, b)
            var record = try mergeRecord(await pair.read())
            try a.file.write("left")
            try a.git("commit", "-am", "left")
            try b.file.write("right")
            try b.git("commit", "-am", "right")
            try b.file.write("left")
            let overlap = try await pair.read()
            #expect(try await mergeAfterWaiting(pair, overlap, since: record) == nil)
            #expect(try await pair.read() == overlap)
            try b.git("reset", "-q", "--hard", "HEAD~1")
            try b.file.write("left")
            try b.git("commit", "-am", "left")
            for repo in [a, b] { try repo.url.appending(path: "guide").write("new") }
            try b.git("add", "guide")
            try b.git("commit", "-m", "guide")
            let ahead = try await pair.read()
            #expect(try await mergeAfterWaiting(pair, ahead, since: record) == nil)
            record.baseline = ahead.local.git
            try a.git("reset", "-q", "--mixed", "HEAD~1")
            try a.git("commit", "-am", "rewritten")
            let rewritten = try await pair.read()
            #expect(try await mergeAfterWaiting(pair, rewritten, since: record) == nil)
            #expect(try await pair.read() == rewritten)
        }
    }

    @Test func syncsInactiveBranchesInBothDirectionsWithoutCheckingThemOut() async throws {
        try await withPair { mac, box in
            let pair = localPair(mac, box)
            for (repo, name) in [(mac, "feature/login"), (box, "server")] {
                try repo.git("switch", "-q", "-c", name)
                try repo.file.write(name)
                try repo.git("commit", "-am", name)
                try repo.git("switch", "-q", "main")
                try repo.git("pack-refs", "--all")
            }
            try mac.git("tag", "local-tag")
            try mac.git("update-ref", "refs/remotes/origin/private", "HEAD")
            let initial = try await pair.read()
            #expect(throws: ActionError.self) { try initial.common() }
            let index = try Data(contentsOf: box.url.appending(path: ".git/index"))
            try await pair.syncBranches(initial) {}
            let synced = try await pair.read()
            #expect(try synced.common() == initial.local.git)
            #expect(try box.git("show", "feature/login:file") == "feature/login")
            #expect(try mac.git("show", "server:file") == "server")
            #expect(try box.git("for-each-ref", "refs/tags", "refs/remotes").isEmpty)
            #expect(try Data(contentsOf: box.url.appending(path: ".git/index")) == index)
            #expect(box.file.text == "initial")
            for (repo, name) in [(box, "feature/login"), (mac, "server")] {
                try repo.git("switch", "-q", name)
                try repo.git("commit", "--allow-empty", "-m", "next")
                try repo.git("switch", "-q", "main")
            }
            try await pair.syncBranches(pair.read()) {}
            let latest = try await pair.read(preflight: true)
            #expect(try latest.common() == initial.local.git)
            #expect(try mac.git("log", "-1", "--format=%s", "feature/login") == "next")
            #expect(try box.git("log", "-1", "--format=%s", "server") == "next")
            try box.git("branch", "-D", "server")
            try await pair.syncBranches(pair.read()) {}
            #expect(try await pair.read().common() == initial.local.git)
        }
    }

    @Test func protectsDivergedOccupiedAndConcurrentlyChangedInactiveBranches() async throws {
        try await withPair { mac, box in
            let pair = localPair(mac, box)
            for (repo, message) in [(mac, "one"), (box, "two")] {
                try repo.git("switch", "-q", "-c", "topic")
                try repo.git("commit", "--allow-empty", "-m", message)
                try repo.git("switch", "-q", "main")
            }
            let initial = try await pair.read()
            let diverged = try await pair.syncBranches(initial) {}
            #expect(!diverged.hasUpdates)
            #expect(diverged.reviews == [initial.review("topic", .divergent)])
            #expect(try await pair.read() == initial)
            try box.git("branch", "-f", "topic", "main")
            let aligned = try await pair.read()
            let rewind = try await pair.syncBranches(aligned, agreed: aligned.local.branches) {}
            #expect(rewind.reviews == [aligned.review("topic", .rewound)])
            #expect(try await pair.read() == aligned)
            await #expect(throws: ActionError.self) {
                try await mac.peer.transfer(aligned.local, to: box.peer, expecting: aligned.remote,
                                            branchUpdates: ["topic": try #require(aligned.local.branches["topic"])]) {
                    try box.git("branch", "concurrent")
                }
            }
            let linked = box.url.deletingLastPathComponent().appending(path: "linked")
            try box.git("worktree", "add", "-q", linked.path, "topic")
            let linkedPath = try box.git("-C", linked.path, "rev-parse", "--show-toplevel")
            let occupied = try await pair.read()
            let partial = try await pair.syncBranches(occupied) {}
            #expect(partial.reviews == [occupied.review("topic", .occupied, updating: .server,
                                                        remoteWorktree: GitOccupiedWorktree(path: linkedPath, state: .clean),
                                                        canUpdateMac: true, canUpdateServer: false)])
            #expect(partial.send.isEmpty)
            #expect(partial.receive.keys.sorted() == ["concurrent"])
            #expect(try box.git("rev-parse", "topic") == box.git("rev-parse", "main"))
            #expect(try mac.git("rev-parse", "topic") == initial.local.branches["topic"])
            #expect(try mac.git("rev-parse", "concurrent") == box.git("rev-parse", "concurrent"))
            #expect(try await pair.read().remote == occupied.remote)
        }
    }

    @Test func conflictingNamesAreIsolatedFromSafeTransfersInBothDirections() async throws {
        try await withPair { mac, box in
            let pair = localPair(mac, box)
            try mac.git("branch", "fix")
            try box.git("branch", "fix/login")
            try mac.git("branch", "laptop")
            try box.git("branch", "server")
            let state = try await pair.read()
            let plan = try await pair.syncBranches(state) {}
            #expect(plan.reviews == [state.review("fix", .collision), state.review("fix/login", .collision)])
            let latest = try await pair.read()
            #expect(latest.local.branches.keys.sorted() == ["fix", "laptop", "main", "server"])
            #expect(latest.remote.branches.keys.sorted() == ["fix/login", "laptop", "main", "server"])
        }
    }

    @Test func oldStageReceiptCannotUndoASoftResetEvenWhenBothSnapshotsMatch() async throws {
        try await withPair { mac, box in
            let pair = localPair(mac, box)
            try box.git("update-index", "--chmod=+x", "file")
            let state = try await pair.read()
            let delivery = try #require(GitStageDelivery(fromMac: false, before: state.local.git, staged: state.remote.git))
            let record = GitHandoffRecord(
                handoff: GitHandoff(folderID: "docs", serverID: DemoScenario.serverID, path: "Repo"),
                access: GitHandoffAccess(target: SSHTarget(destination: "box"), localRoot: mac.url.path, remoteRoot: box.url.path),
                localIdentity: state.local.identity, remoteIdentity: state.remote.identity, baseline: state.local.git, delivery: delivery)
            try await pair.remote.transfer(state.remote, to: pair.local, expecting: state.local,
                                           baseline: record.baseline, operation: .stage(token: delivery.id)) {}
            try box.git("commit", "-m", "cart")
            let gap = try await pair.read()
            #expect(try gap.plan(since: record) == .compareCommit)
            #expect(try await pair.confirmedDelivery(gap, record: record, fromMac: false) == delivery)
            try mac.git("fetch", "-q", "--no-tags", box.url.path, "main")
            try mac.git("reset", "--soft", gap.remote.git.revision.commit)
            try mac.git("reset", "--soft", gap.local.git.revision.commit)
            let reset = try await pair.read()
            #expect(reset == gap)
            #expect(try await pair.confirmedDelivery(reset, record: record, fromMac: false) == nil)
            await #expect(throws: ActionError.self) {
                try await pair.remote.transfer(gap.remote, to: pair.local, expecting: gap.local,
                                               operation: .advance(delivery: delivery)) {}
            }
            #expect(try await pair.read() == reset)
        }
    }

    @Test func concurrentStagingStopsAnApprovedAdvance() async throws {
        try await withPair { mac, box in
            let pair = localPair(mac, box)
            for repo in [mac, box] { try repo.git("update-index", "--chmod=+x", "file") }
            try box.git("commit", "-m", "cart")
            let state = try await pair.read()
            #expect(try await pair.commitReview(state).destination == .mac)
            await #expect(throws: ActionError.self) {
                try await pair.remote.transfer(state.remote, to: pair.local, expecting: state.local,
                                               operation: .advance(delivery: nil)) {
                    try mac.git("update-index", "--chmod=-x", "file")
                }
            }
            #expect(try mac.git("rev-parse", "HEAD") == state.local.git.revision.commit)
            #expect(try mac.git("diff", "--cached").isEmpty)
            #expect(!mac.url.appending(path: ".git/syncbar-backups/pending").exists)
        }
    }

    @Test func unbornStagingAndFirstCommitTransferInBothDirections() async throws {
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let mac = try Checkout(at: temp.appending(path: "mac"), unborn: true)
        let box = try Checkout(at: temp.appending(path: "box"), unborn: true)
        for repo in [mac, box] { try repo.url.appending(path: "notes").write("still editing") }
        let fresh = try await box.peer.inspect(preflight: true)
        #expect(fresh.git.revision.commit.isEmpty)
        #expect(!box.url.appending(path: ".git/index").exists)
        try mac.file.write("partially staged")
        try mac.git("add", "file")
        try mac.git("add", "-N", "notes")
        try mac.file.write("initial")
        let staged = try await mac.peer.inspect(preflight: true)
        try await mac.peer.transfer(staged, to: box.peer, expecting: fresh, baseline: fresh.git) {}
        let received = try await box.peer.inspect(preflight: true)
        #expect(received.git == staged.git)
        #expect(try box.git("for-each-ref", "refs/heads").isEmpty)
        #expect(try box.git("status", "--porcelain") == mac.git("status", "--porcelain"))
        #expect(try box.git("show", ":file") == "partially staged")
        #expect(box.file.text == "initial")
        let backup = try box.git("for-each-ref", "--format=%(refname)", "refs/syncbar/backups")
        #expect(backup.hasSuffix("/index"))
        #expect(try box.git("ls-tree", backup).isEmpty)
        try box.git("commit", "-m", "first commit")
        let committed = try await box.peer.inspect(preflight: true)
        try await box.peer.transfer(committed, to: mac.peer, expecting: staged, baseline: staged.git) {}
        #expect(try await mac.peer.inspect(preflight: true).git == committed.git)
        #expect(try mac.git("show", "HEAD:file") == "partially staged")
        #expect(mac.file.text == "initial")
        #expect(mac.url.appending(path: "notes").text == "still editing")
    }

    @Test func firstCommitCanArriveBeforeTheFirstIndex() async throws {
        try await withPair { mac, box in
            let empty = try Checkout(at: box.url.appending(path: "new"), unborn: true)
            let fresh = try await empty.peer.inspect()
            let committed = try await mac.peer.inspect()
            await #expect(throws: ActionError.self) {
                try await empty.peer.transfer(fresh, to: mac.peer, expecting: committed, baseline: committed.git) {}
            }
            #expect(try await mac.peer.inspect() == committed)
            try await mac.peer.transfer(committed, to: empty.peer, expecting: fresh, baseline: fresh.git) {}
            #expect(try await empty.peer.inspect(preflight: true).git == committed.git)
            #expect(try empty.git("rev-list", "--count", "HEAD") == "1")
            #expect(empty.file.text == "initial")
        }
    }

    @Test func brokenBranchesAndMissingIndexesAreNotFreshRepositories() async throws {
        try await withPair { mac, box in
            try FileManager.default.removeItem(at: mac.url.appending(path: ".git/index"))
            await #expect(throws: ActionError.self) { try await mac.peer.inspect() }
            let branch = box.url.appending(path: ".git/refs/heads/main")
            try branch.write("not a commit\n")
            await #expect(throws: ActionError.self) { try await box.peer.inspect() }
            try FileManager.default.removeItem(at: branch)
            await #expect(throws: ActionError.self) { try await box.peer.inspect() }
        }
    }

    @Test func carriesStagingThenLocalCommitsAndBranchSwitchesWithoutTouchingFiles() async throws {
        try await withPair { mac, box in
            let original = try box.git("rev-parse", "HEAD")
            try mac.url.appending(path: ".stignore").write("/.git\n")
            try box.url.appending(path: ".stfolder/marker").write("different peer")
            try mac.file.write("only staged")
            try mac.git("add", "file")
            try box.file.write("important previous staging")
            try box.git("add", "file")
            for checkout in [mac, box] {
                try checkout.file.write("more edits since staging")
                try checkout.url.appending(path: "new file").write("untracked work")
            }
            let oldIndex = try Data(contentsOf: box.url.appending(path: ".git/index"))
            // At this layer the session has already chosen a direction using the last agreed index.
            func transfer(_ a: Checkout, _ b: Checkout) async throws {
                let source = try await a.peer.inspect(preflight: true)
                let target = try await b.peer.inspect()
                try await a.peer.transfer(source, to: b.peer, expecting: target) {}
                #expect(try await b.peer.inspect().git == source.git)
                #expect(b.file.text == "more edits since staging")
                #expect(b.url.appending(path: "new file").text == "untracked work")
                try b.git("fsck", "--full", "--no-dangling")
            }
            try await transfer(mac, box)
            #expect(try box.git("show", ":file") == "only staged")
            let backups = box.url.appending(path: ".git/syncbar-backups")
            let backup = try #require(FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil).first)
            #expect(try Data(contentsOf: backup.appending(path: "index")) == oldIndex)
            #expect(try box.git("show", "refs/syncbar/backups/\(backup.lastPathComponent)/index:file") == "important previous staging")
            #expect(try box.git("rev-parse", "refs/syncbar/backups/\(backup.lastPathComponent)/head") == original)
            #expect(!backups.appending(path: "pending").exists)
            try mac.git("switch", "-q", "-c", "feature/a")
            try mac.git("commit", "-m", "offline commit")
            try await transfer(mac, box)
            #expect(try box.git("branch", "--show-current") == "feature/a")
            #expect(try box.git("rev-parse", "main") == original)
            let topic = try box.git("rev-parse", "HEAD")
            // Return to the original branch without checking out over the edits in this fixture.
            try box.git("symbolic-ref", "HEAD", "refs/heads/main")
            try box.git("read-tree", "main")
            try await transfer(box, mac)
            #expect(try mac.git("branch", "--show-current") == "main")
            #expect(try mac.git("rev-parse", "feature/a") == topic)
        }
    }

    @Test func rejectsStaleReceiverIndependentCommitsAndCancelledTransfers() async throws {
        try await withPair { mac, box in
            try mac.git("commit", "--allow-empty", "-m", "here")
            let source = try await mac.peer.inspect()
            let before = try await box.peer.inspect()
            await #expect(throws: CancellationError.self) {
                try await mac.peer.transfer(source, to: box.peer, expecting: before) { throw CancellationError() }
            }
            await #expect(throws: ActionError.self) {
                try await mac.peer.transfer(source, to: box.peer, expecting: before) {
                    try box.file.write("editing during transfer")
                    try box.git("add", "file")
                }
            }
            #expect(try box.git("show", ":file") == "editing during transfer")
            try box.git("commit", "-m", "there")
            try box.file.write("initial")
            let diverged = try await box.peer.inspect()
            #expect(diverged.files == source.files)
            await #expect(throws: ActionError.self) {
                try await mac.peer.transfer(source, to: box.peer, expecting: diverged) {}
            }
            #expect(try await box.peer.inspect() == diverged)
            #expect(!box.url.appending(path: ".git/index.lock").exists)
            #expect(!box.url.appending(path: ".git/syncbar-backups/pending").exists)
        }
    }

    @Test func leavesOtherWorktreesAloneAndProtectsTheirBranches() async throws {
        try await withPair { mac, box in
            let linked = box.url.deletingLastPathComponent().appending(path: "other worktree")
            try box.git("worktree", "add", "-q", "-b", "protected", linked.path)
            let work = linked.appending(path: "file")
            try work.write("unsaved on the other branch")
            let protected = try box.git("rev-parse", "protected")
            try box.url.appending(path: ".git/REBASE_HEAD").write(protected + "\n")
            let initial = try await box.peer.inspect(preflight: true)
            try mac.git("commit", "--allow-empty", "-m", "unrelated main work")
            let main = try await mac.peer.inspect()
            try await mac.peer.transfer(main, to: box.peer, expecting: initial) {}
            let after = try await box.peer.inspect()
            #expect(after.git == main.git)
            try mac.git("switch", "-q", "-c", "protected")
            let topic = try await mac.peer.inspect()
            await #expect(throws: ActionError.self) {
                try await mac.peer.transfer(topic, to: box.peer, expecting: after) {}
            }
            #expect(try await box.peer.inspect() == after)
            #expect(try box.git("rev-parse", "protected") == protected)
            #expect(work.text == "unsaved on the other branch")
            #expect(try box.git("branch", "--show-current") == "main")
        }
    }

    @Test func namesTheBlockingBranchAndCanRetryWithoutManualRecovery() async throws {
        try await withPair { mac, box in
            try mac.git("switch", "-q", "-c", "fix")
            try box.git("switch", "-q", "-c", "fix")
            try mac.git("branch", "-m", "fix/login")
            let incoming = try await mac.peer.inspect()
            let initial = try await box.peer.inspect()
            var sender = mac.peer
            sender.run = { script, request, target, timeout in
                let fields = try JSONSerialization.jsonObject(with: request) as? [String: Any]
                #expect(fields?["action"] as? String != "export")
                return try await GitHandoffTransport.run(script: script, request: request, on: target, timeout: timeout)
            }
            sender.runStream = { script, request, senderTarget, makeReceiver, receiverTarget, timeout in
                let fields = try JSONSerialization.jsonObject(with: request) as? [String: Any]
                #expect(fields?["action"] as? String != "exportStream")
                return try await GitHandoffTransport.stream(script: script, senderRequest: request, from: senderTarget,
                                                            makeReceiverRequest: makeReceiver, to: receiverTarget, idleTimeout: timeout)
            }
            do {
                try await sender.transfer(incoming, to: box.peer, expecting: initial, baseline: initial.git) {}
                Issue.record("The conflicting branch name should have been rejected")
            } catch let error as ActionError {
                #expect(error.message.contains("“fix”") && error.message.contains("“fix/login”"))
            }
            #expect(!box.url.appending(path: ".git/syncbar-backups/pending").exists)
            #expect(try await box.peer.inspect() == initial)
            try mac.git("branch", "-m", "fix-login")
            let retry = try await mac.peer.inspect()
            try await mac.peer.transfer(retry, to: box.peer, expecting: initial, baseline: initial.git) {}
            #expect(try box.git("branch", "--show-current") == "fix-login")
        }
    }

    @Test func failedReferencePreparationDoesNotLeaveAnInterruptionMarker() async throws {
        try await withPair { mac, box in
            // Git cannot create any of the backup refs below this existing ref.
            try box.git("update-ref", "refs/syncbar", "HEAD")
            try mac.git("commit", "--allow-empty", "-m", "new tip")
            let incoming = try await mac.peer.inspect()
            let initial = try await box.peer.inspect()
            await #expect(throws: ActionError.self) {
                try await mac.peer.transfer(incoming, to: box.peer, expecting: initial, baseline: initial.git) {}
            }
            #expect(!box.url.appending(path: ".git/syncbar-backups/pending").exists)
            #expect(!box.url.appending(path: ".git/index.lock").exists)
            #expect(try await box.peer.inspect() == initial)
            try box.git("update-ref", "-d", "refs/syncbar")
            try await mac.peer.transfer(incoming, to: box.peer, expecting: initial, baseline: initial.git) {}
            #expect(try await box.peer.inspect().git == incoming.git)
        }
    }

    @Test func rewrittenActiveBranchNeedsAnExactBaselineAndKeepsEveryOldTip() async throws {
        try await withPair { mac, box in
            func advance() async throws {
                let incoming = try await mac.peer.inspect()
                let initial = try await box.peer.inspect()
                try await mac.peer.transfer(incoming, to: box.peer, expecting: initial, baseline: initial.git) {}
                #expect(try await box.peer.inspect().git == incoming.git)
                let backups = try box.git("for-each-ref", "--format=%(objectname)", "refs/syncbar/backups")
                #expect(backups.contains(initial.git.revision.commit))
            }
            try mac.git("commit", "--amend", "-m", "rewritten root")
            try await advance()
            try mac.git("commit", "--allow-empty", "-m", "first")
            try await advance()
            let previous = try await box.peer.inspect()
            try mac.git("commit", "--amend", "--allow-empty", "-m", "second")
            let incoming = try await mac.peer.inspect()
            let stale = GitCheckpoint(revision: previous.git.revision, index: "different staging")
            await #expect(throws: ActionError.self) {
                try await mac.peer.transfer(incoming, to: box.peer, expecting: previous, baseline: stale) {}
            }
            #expect(try await box.peer.inspect() == previous)
            try await advance()
            try mac.git("reset", "--soft", "HEAD~1")
            try await advance()
            try mac.git("switch", "-q", "-c", "upstream")
            try mac.git("commit", "--allow-empty", "-m", "upstream change")
            try mac.git("switch", "-q", "main")
            try mac.git("commit", "--allow-empty", "-m", "local change")
            try await advance()
            try mac.git("rebase", "--quiet", "upstream")
            try await advance()
            try box.git("fsck", "--full", "--no-dangling")
        }
    }

    @Test func baselineNeverAllowsOverwritingADifferentBranch() async throws {
        try await withPair { mac, box in
            try box.git("switch", "-q", "-c", "other")
            try box.git("commit", "--allow-empty", "-m", "keep me")
            let tip = try box.git("rev-parse", "HEAD")
            try box.git("switch", "-q", "main")
            try mac.git("switch", "-q", "-c", "other")
            let initial = try await box.peer.inspect()
            let behind = try await mac.peer.inspect()
            await #expect(throws: ActionError.self) {
                try await mac.peer.transfer(behind, to: box.peer, expecting: initial, baseline: initial.git) {}
            }
            try mac.git("commit", "--allow-empty", "-m", "independent")
            let incoming = try await mac.peer.inspect()
            await #expect(throws: ActionError.self) {
                try await mac.peer.transfer(incoming, to: box.peer, expecting: initial, baseline: initial.git) {}
            }
            #expect(try box.git("rev-parse", "other") == tip)
            #expect(try await box.peer.inspect() == initial)
            try box.git("switch", "-q", "other")
            let changedBranch = try await box.peer.inspect()
            await #expect(throws: ActionError.self) {
                try await mac.peer.transfer(behind, to: box.peer, expecting: changedBranch, baseline: initial.git) {}
            }
            #expect(try box.git("rev-parse", "other") == tip)
        }
    }

    @Test func comparesSavedFilesWithTheSendingIndexWhenTrackingChanges() async throws {
        try await withPair { mac, box in
            let saved = "shared example"
            let other = box.url.appending(path: ".env")
            for checkout in [mac, box] {
                try checkout.url.appending(path: ".env").write(saved)
                try checkout.git("add", ".env")
                try checkout.git("commit", "-m", "tracked file")
                try checkout.url.appending(path: ".gitignore").write(".env\n")
            }
            let tracked = try await box.peer.inspect()
            try mac.git("rm", "--cached", ".env")
            let untracked = try await mac.peer.inspect()
            #expect(untracked.files != tracked.files)
            try await mac.peer.transfer(untracked, to: box.peer, expecting: tracked, baseline: tracked.git) {}
            let ignored = try await box.peer.inspect()
            #expect(ignored.git == untracked.git)
            #expect(other.text == saved)

            try mac.git("add", "-f", ".env")
            let forced = try await mac.peer.inspect()
            #expect(forced.files != ignored.files)
            try other.write("different local value")
            await #expect(throws: GitFileMismatch.self) {
                try await mac.peer.transfer(forced, to: box.peer, expecting: ignored, baseline: ignored.git) {}
            }
            #expect(other.text == "different local value")
            #expect(try await box.peer.inspect().git == ignored.git)
            try other.write(saved)
            try await mac.peer.transfer(forced, to: box.peer, expecting: ignored, baseline: ignored.git) {}
            #expect(try box.git("show", ":.env") == saved)
            #expect(try await box.peer.inspect().git == forced.git)
            #expect(other.text == saved)
        }
    }

    @Test func preservesIntentToAddWithoutStagingEmptyFilesOrReadingThemIntoGit() async throws {
        try await withPair { mac, box in
            let script = "nested/* literal\tflags: 40000000\nname"
            for repo in [mac, box] {
                try repo.url.appending(path: ".gitignore").write(".env\n")
                try repo.url.appending(path: ".env").write("saved value")
                try repo.url.appending(path: "empty").write("")
                let executable = repo.url.appending(path: script)
                try executable.write("work in progress")
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
                try FileManager.default.createSymbolicLink(atPath: repo.url.appending(path: "link").path,
                                                           withDestinationPath: "file")
            }
            try mac.git("add", "-N", "empty")
            try box.git("add", "empty")
            let intended = try await mac.peer.inspect(preflight: true)
            let staged = try await box.peer.inspect(preflight: true)
            #expect(try mac.git("ls-files", "--stage") == box.git("ls-files", "--stage"))
            #expect(intended.git.index != staged.git.index)

            try mac.git("--literal-pathspecs", "add", "-N", "-f", "--", ".env", script, "link")
            let source = try await mac.peer.inspect()
            #expect(source.files != staged.files)
            try await mac.peer.transfer(source, to: box.peer, expecting: staged, baseline: staged.git) {}
            #expect(try await box.peer.inspect(preflight: true).git == source.git)
            #expect(try box.git("status", "--porcelain") == mac.git("status", "--porcelain"))
            #expect(try box.git("diff", "--cached", "--name-only").isEmpty)
            #expect(box.url.appending(path: ".env").text == "saved value")
            #expect(box.url.appending(path: script).text == "work in progress")

            try box.git("add", "empty")
            let actual = try await box.peer.inspect()
            try await box.peer.transfer(actual, to: mac.peer, expecting: source, baseline: source.git) {}
            #expect(try mac.git("diff", "--cached", "--name-only") == "empty")
            #expect(try await mac.peer.inspect(preflight: true).git == actual.git)
        }
    }

    @Test func cancellationWhileHoldingTheIndexLockReleasesIt() async throws {
        try await withPair { mac, box in
            try mac.git("commit", "--allow-empty", "-m", "cancelled")
            let incoming = try await mac.peer.inspect()
            let initial = try await box.peer.inspect()
            let lock = box.url.appending(path: ".git/index.lock")
            let transfer = Task {
                try await mac.peer.transfer(incoming, to: box.peer, expecting: initial, baseline: initial.git) {}
            }
            defer { transfer.cancel() }
            let deadline = ContinuousClock.now + .seconds(20)
            while !lock.exists && .now < deadline { try await Task.sleep(for: .milliseconds(2)) }
            try #require(lock.exists)
            transfer.cancel()
            await #expect(throws: CancellationError.self) { try await transfer.value }
            try await eventually("the helper removes its own lock", within: 5) { !lock.exists }
            #expect(!box.url.appending(path: ".git/syncbar-backups/pending").exists)
            #expect(try await box.peer.inspect() == initial)
            try box.git("add", "file")
        }
    }

    @Test func symlinkedHooksAndRegisteredAgentWorktreesAreSafeToIgnore() async throws {
        try await withPair { mac, box in
            let linked = mac.url.appending(path: ".claude/worktrees/helper")
            try mac.git("worktree", "add", "-q", "-b", "agent", linked.path)
            try linked.appending(path: "file").write("other worktree content")
            let hook = mac.url.appending(path: ".git/hooks/post-checkout")
            try FileManager.default.createSymbolicLink(at: hook, withDestinationURL: box.file)
            let initial = try await mac.peer.inspect(preflight: true)
            #expect(try await box.peer.inspect().files == initial.files)
            try box.git("switch", "-q", "-c", "agent")
            let occupied = try await box.peer.inspect()
            await #expect(throws: ActionError.self) {
                try await box.peer.transfer(occupied, to: mac.peer, expecting: initial) {}
            }
            #expect(linked.appending(path: "file").text == "other worktree content")
            #expect(try await mac.peer.inspect() == initial)
        }
    }

    @Test func checkoutIdentityDoesNotDependOnTheMountNumber() async throws {
        try await withPair { mac, _ in
            let state = try await mac.peer.inspect()
            let attributes = try FileManager.default.attributesOfItem(atPath: mac.url.appending(path: ".git").path)
            let inode = try #require(attributes[.systemFileNumber] as? NSNumber)
            let canonical = try #require(realpath(mac.url.path, nil))
            defer { free(canonical) }
            let data = Data("\(String(cString: canonical)):\(inode)".utf8)
            #expect(state.identity == SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
    }

    @Test func refusesUnfinishedOperationsConflictCopiesAndLinks() async throws {
        try await withPair { mac, box in
            for path in [".git/index.lock", ".git/MERGE_HEAD", ".git/rebase-merge/head-name", ".git/syncbar-backups/pending",
                         ".git/objects/fe/ab.sync-conflict-20261227-015512-ABCDEFG",
                         "dir/file.sync-conflict-20261227-015512-ABCDEFG"] {
                let marker = mac.url.appending(path: path)
                try marker.write("preserve")
                await #expect(throws: ActionError.self) { try await mac.peer.inspect(preflight: true) }
                #expect(marker.text == "preserve")
                try FileManager.default.removeItem(at: marker)
                if path.contains("rebase-merge") { try FileManager.default.removeItem(at: marker.deletingLastPathComponent()) }
            }
            try FileManager.default.createSymbolicLink(at: mac.url.appending(path: ".git/refs/other"), withDestinationURL: box.url)
            await #expect(throws: ActionError.self) { try await mac.peer.inspect(preflight: true) }
            #expect(box.file.text == "initial")
        }
    }

    @Test func reusesLargeWorkingTreeBlobsAndTransfersOver80MiBPacksWithoutCap() async throws {
        try await withPair { mac, box in
            // 1. Working-tree blob reuse: commit a 10 MiB random file that is already in receiver's working tree.
            var random = [UInt8](repeating: 0, count: 10 * 1024 * 1024)
            try #require(SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess)
            let tenMiB = Data(random)
            try tenMiB.write(to: mac.url.appending(path: "media.bin"))
            try tenMiB.write(to: box.url.appending(path: "media.bin"))
            try mac.git("add", "media.bin")
            try mac.git("commit", "-m", "add large working file")
            let src1 = try await mac.peer.inspect()
            let dst1 = try await box.peer.inspect()
            let reusePackBytes = Mutex<Int64>(0)
            try await mac.peer.transfer(src1, to: box.peer, expecting: dst1, baseline: dst1.git,
                                        onPackBytes: { bytes in reusePackBytes.withLock { $0 = bytes } }) {}
            #expect(reusePackBytes.withLock { $0 } < 16 * 1024)
            #expect(try await box.peer.inspect(preflight: true).git == src1.git)
            #expect(try Data(contentsOf: box.url.appending(path: "media.bin")) == tenMiB)
            try box.git("fsck", "--full", "--no-dangling")

            // 2. Historical pack genuinely exceeding 80 MiB: commit 85 MiB random file and remove it from working tree.
            let bigURL = mac.url.appending(path: "archive.bin")
            FileManager.default.createFile(atPath: bigURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: bigURL)
            for _ in 0..<85 {
                var buf = [UInt8](repeating: 0, count: 1024 * 1024)
                try #require(SecRandomCopyBytes(kSecRandomDefault, buf.count, &buf) == errSecSuccess)
                try handle.write(contentsOf: buf)
            }
            try handle.close()
            try mac.git("add", "archive.bin")
            try mac.git("commit", "-m", "large historical object")
            try mac.git("rm", "archive.bin")
            try mac.git("commit", "-m", "drop large file from working tree")
            let src2 = try await mac.peer.inspect()
            let dst2 = try await box.peer.inspect()
            let streamedBytes = Mutex<Int64>(0)
            try await mac.peer.transfer(src2, to: box.peer, expecting: dst2, baseline: dst2.git,
                                        onPackBytes: { bytes in streamedBytes.withLock { $0 = bytes } }) {}
            #expect(streamedBytes.withLock { $0 } > 80 * 1024 * 1024)
            #expect(try await box.peer.inspect(preflight: true).git == src2.git)
            #expect(try box.git("rev-list", "--count", "HEAD") == "4")
            try box.git("fsck", "--full", "--no-dangling")
        }
    }

    @Test func parallelBatchInspectDetectsEditsPermissionsAndSymlinks() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let names = ["repo-a", "repo-b", "repo-c", "repo-d"]
        var checkouts: [Checkout] = []
        for name in names {
            checkouts.append(try Checkout(at: root.appending(path: name)))
        }
        let batchPeer = GitHandoffPeer(root: root.path, path: "")
        let first = try await batchPeer.batch(names, preflight: false, cache: [:])
        let caches = Dictionary(uniqueKeysWithValues: zip(names, first).compactMap { name, res in res.cache.map { (name, $0) } })
        #expect(caches.count == names.count)
        let warm = try await batchPeer.batch(names, preflight: false, cache: caches)
        #expect(try zip(first, warm).allSatisfy { try $0.checked(server: false) == $1.checked(server: false) })

        // Mutate content in repo-a, exec bit in repo-b, symlink in repo-c.
        try checkouts[0].file.write("updated")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: checkouts[1].file.path)
        try FileManager.default.createSymbolicLink(atPath: checkouts[2].url.appending(path: "link").path, withDestinationPath: "file")
        let changed = try await batchPeer.batch(names, preflight: false, cache: caches)
        #expect(try changed[0].checked(server: false).files != first[0].checked(server: false).files)
        #expect(try changed[1].checked(server: false).files != first[1].checked(server: false).files)
        #expect(try changed[2].checked(server: false).files != first[2].checked(server: false).files)
        #expect(try changed[3].checked(server: false).files == first[3].checked(server: false).files)
    }

    @Test func midStreamFailureLeavesNoPartialPacksTempDirsOrLocks() async throws {
        try await withPair { mac, box in
            try mac.file.write("new commit content")
            try mac.git("add", "file")
            try mac.git("commit", "-m", "aborted commit")
            try box.file.write("new commit content")
            let incoming = try await mac.peer.inspect()
            let initial = try await box.peer.inspect()
            let packsBefore = Set((try? FileManager.default.contentsOfDirectory(atPath: box.url.appending(path: ".git/objects/pack").path)) ?? [])

            // Simulate sender aborting mid-stream before pack EOF while receiver runs the real GitHandoff helper + git index-pack.
            var failingSender = mac.peer
            failingSender.runStream = { script, senderRequest, senderTarget, makeReceiver, receiverTarget, timeout in
                let injected = script.replacing(
                    "    if action in (\"exportStream\", \"seedExportStream\"):\n        ctx.stream_export(request, state, out, is_seed=(action == \"seedExportStream\"))\n        return None",
                    with: """
                        if action in ("exportStream", "seedExportStream"):
                            write_meta(out, {"ready": True, "tree": "0" * 40, "objectFormat": "sha1"})
                            write_frame(out, b"D", b"PACK\\x00\\x00\\x00\\x02\\x00\\x00\\x00\\x01")
                            write_meta(out, {"error": "Simulated mid-stream sender change."})
                            return None
                    """
                )
                return try await GitHandoffTransport.stream(
                    script: injected,
                    senderRequest: senderRequest,
                    from: senderTarget,
                    makeReceiverRequest: makeReceiver,
                    to: receiverTarget,
                    idleTimeout: timeout
                )
            }
            let failure = await #expect(throws: ActionError.self) {
                try await failingSender.transfer(incoming, to: box.peer, expecting: initial, baseline: initial.git) {}
            }
            #expect(failure?.message.contains("Simulated mid-stream sender change.") == true)
            let packsAfter = Set((try? FileManager.default.contentsOfDirectory(atPath: box.url.appending(path: ".git/objects/pack").path)) ?? [])
            let gitEntries = try FileManager.default.contentsOfDirectory(atPath: box.url.appending(path: ".git").path)
            #expect(packsAfter == packsBefore)
            #expect(!gitEntries.contains { $0.hasPrefix(".syncbar-pack-") })
            #expect(!box.url.appending(path: ".git/index.lock").exists)
            #expect(!box.url.appending(path: ".git/syncbar-backups/pending").exists)
            #expect(try await box.peer.inspect() == initial)
        }
    }

    @Test func fileMismatchDiagnosisReportsMissingPermissionAndContentDifferences() async throws {
        try await withPair { mac, box in
            let pair = localPair(mac, box)
            try mac.url.appending(path: "mac-only.txt").write("hello")
            let onlyMac = await pair.diagnoseFileMismatch(serverName: "homeserver")
            #expect(onlyMac.contains("mac-only.txt (only on This Mac)"))

            try box.url.appending(path: "mac-only.txt").write("hello")
            try box.url.appending(path: "server-only.txt").write("world")
            let onlyServer = await pair.diagnoseFileMismatch(serverName: "homeserver")
            #expect(onlyServer.contains("server-only.txt (only on homeserver)"))

            try mac.url.appending(path: "server-only.txt").write("world")
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mac.file.path)
            let perm = await pair.diagnoseFileMismatch(serverName: "homeserver")
            #expect(perm.contains("file (executable permission differs)"))

            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: mac.file.path)
            try box.file.write("different content")
            let content = await pair.diagnoseFileMismatch(serverName: "homeserver")
            #expect(content.contains("file (contents differ)"))

            try mac.file.write("different content")
            let matched = await pair.diagnoseFileMismatch(serverName: "homeserver")
            #expect(matched == GitHandoffPair.State.filesDiffer)

            // Symlink vs regular file difference.
            try mac.url.appending(path: "entry").write("regular")
            try FileManager.default.createSymbolicLink(atPath: box.url.appending(path: "entry").path, withDestinationPath: "file")
            let sym = await pair.diagnoseFileMismatch(serverName: "homeserver")
            #expect(sym.contains("entry (symlink vs file)"))
            try FileManager.default.removeItem(at: mac.url.appending(path: "entry"))
            try FileManager.default.removeItem(at: box.url.appending(path: "entry"))

            // When indexes differ (a gitignored file is force-staged on Mac while identical on disk),
            // passing the sender's listing avoids phantom "(only on This Mac)" diffs and reports the real mismatch.
            try mac.url.appending(path: ".gitignore").write("dist/\n")
            try box.url.appending(path: ".gitignore").write("dist/\n")
            try mac.git("add", ".gitignore")
            try mac.git("commit", "-m", "ignore dist")
            try box.git("add", ".gitignore")
            try box.git("fetch", "-q", "--no-tags", mac.url.path, "main")
            try box.git("reset", "--hard", "-q", try mac.git("rev-parse", "HEAD"))
            try mac.url.appending(path: "dist/a.js").write("same-build")
            try box.url.appending(path: "dist/a.js").write("same-build")
            try mac.git("add", "-f", "dist/a.js")
            try mac.url.appending(path: "real.txt").write("mac-v")
            try box.url.appending(path: "real.txt").write("box-v")
            let srcState = try await mac.peer.inspect()
            let dstState = try await box.peer.inspect()
            do {
                try await mac.peer.transfer(srcState, to: box.peer, expecting: dstState, baseline: dstState.git) {}
                Issue.record("Expected GitFileMismatch")
            } catch let mismatch as GitFileMismatch {
                let listing = try #require(mismatch.listing)
                let diagnosed = await pair.diagnoseFileMismatch(serverName: "homeserver",
                                                                receiverListing: (true, listing, mismatch.intent))
                #expect(diagnosed.contains("real.txt (contents differ)"))
                #expect(!diagnosed.contains("dist/a.js"))
            }
        }
    }

    @Test func backupPruningTrimsOldGroupsWhileKeepingRecentAndUnconsumedDeliveries() async throws {
        try await withPair { mac, box in
            let head = try box.git("rev-parse", "HEAD")
            let backupsDir = box.url.appending(path: ".git/syncbar-backups")
            try FileManager.default.createDirectory(at: backupsDir, withIntermediateDirectories: true)
            let oldDate = Date.now.addingTimeInterval(-7200)

            // Create 30 old backup groups (both directories and refs).
            var oldIDs = [String]()
            for i in 0..<30 {
                let ts = 0x65a00000 + i
                let bid = String(format: "%08x%024x", ts, i + 1)
                oldIDs.append(bid)
                let dir = backupsDir.appending(path: bid)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let stateFile = dir.appending(path: "state.json")
                try Data("{}".utf8).write(to: stateFile)
                let itemDate = oldDate.addingTimeInterval(Double(i))
                try FileManager.default.setAttributes([.modificationDate: itemDate], ofItemAtPath: stateFile.path)
                try FileManager.default.setAttributes([.modificationDate: itemDate], ofItemAtPath: dir.path)
                try box.git("update-ref", "refs/syncbar/backups/\(bid)/head", head)
                let looseRef = box.url.appending(path: ".git/refs/syncbar/backups/\(bid)/head")
                if looseRef.exists {
                    try FileManager.default.setAttributes([.modificationDate: itemDate], ofItemAtPath: looseRef.path)
                }
            }

            // Pack all refs to verify packed old timestamp-prefixed backups are pruned cleanly too,
            // AND plant a Git symref under refs/syncbar/backups pointing at refs/heads/main
            // to prove prune_backups NEVER dereferences symrefs or deletes real branches.
            try box.git("pack-refs", "--all")
            let symID = "65a00001000000000000000000000099"
            try box.git("symbolic-ref", "refs/syncbar/backups/\(symID)/head", "refs/heads/main")
            let symRef = box.url.appending(path: ".git/refs/syncbar/backups/\(symID)/head")
            if symRef.exists {
                try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: symRef.path)
            }

            // Create 1 very old UNCONSUMED delivery receipt (delivered without consumed): MUST be preserved.
            let receiptID = "65000000000000000000000000000099"
            let receiptDir = backupsDir.appending(path: receiptID)
            try FileManager.default.createDirectory(at: receiptDir, withIntermediateDirectories: true)
            let deliveredFile = receiptDir.appending(path: "delivered")
            try Data("stamp".utf8).write(to: deliveredFile)
            let veryOld = Date.now.addingTimeInterval(-86400)
            try FileManager.default.setAttributes([.modificationDate: veryOld], ofItemAtPath: deliveredFile.path)
            try FileManager.default.setAttributes([.modificationDate: veryOld], ofItemAtPath: receiptDir.path)
            try box.git("update-ref", "refs/syncbar/backups/\(receiptID)/head", head)
            let receiptRef = box.url.appending(path: ".git/refs/syncbar/backups/\(receiptID)/head")
            if receiptRef.exists {
                try FileManager.default.setAttributes([.modificationDate: veryOld], ofItemAtPath: receiptRef.path)
            }

            // Run one normal active transfer to trigger post-apply pruning.
            try mac.git("commit", "--allow-empty", "-m", "trigger prune")
            let incoming = try await mac.peer.inspect()
            let initial = try await box.peer.inspect()
            try await mac.peer.transfer(incoming, to: box.peer, expecting: initial, baseline: initial.git) {}

            // Real main branch MUST still exist at incoming's commit (never deleted via symref dereference).
            #expect(try box.git("rev-parse", "refs/heads/main") == incoming.git.revision.commit)

            // 30 old + 1 unconsumed + 1 new = 32 groups (symref ignored).
            // Newest 25 (1 new + 24 newest old) + 1 protected unconsumed receipt = 26 remain; oldest 6 oldIDs pruned.
            let remainingDirs = Set((try FileManager.default.contentsOfDirectory(atPath: backupsDir.path)))
            let remainingRefs = try box.git("for-each-ref", "--format=%(refname)", "refs/syncbar/backups")
                .split(separator: "\n").map(String.init)
            #expect(remainingDirs.contains(receiptID))
            #expect(remainingRefs.contains("refs/syncbar/backups/\(receiptID)/head"))
            for pruned in oldIDs.prefix(6) {
                #expect(!remainingDirs.contains(pruned))
                #expect(!remainingRefs.contains("refs/syncbar/backups/\(pruned)/head"))
            }
            for kept in oldIDs.suffix(24) {
                #expect(remainingDirs.contains(kept))
                #expect(remainingRefs.contains("refs/syncbar/backups/\(kept)/head"))
            }
            #expect(remainingDirs.count == 26)
        }
    }

    @Test func deletedInactiveBranchIsReportedForReviewAndProtectsOccupiedOrMovedBranches() async throws {
        try await withPair { mac, box in
            let pair = localPair(mac, box)
            try mac.git("switch", "-q", "-c", "topic")
            try mac.git("commit", "--allow-empty", "-m", "topic work")
            let topicTip = try mac.git("rev-parse", "HEAD")
            try mac.git("switch", "-q", "main")
            try await pair.syncBranches(pair.read()) {}
            let synced = try await pair.read()
            let agreed = synced.agreements()
            #expect(agreed["topic"] == topicTip)

            // Deleting topic on Mac preserves agreed["topic"] and surfaces a .deleted review on server.
            try mac.git("branch", "-D", "topic")
            let afterDelete = try await pair.read()
            let preserved = afterDelete.agreements(since: agreed)
            #expect(preserved["topic"] == topicTip)
            let plan = try await pair.branchPlan(afterDelete, agreed: preserved)
            #expect(!plan.hasUpdates)
            #expect(plan.reviews == [afterDelete.review("topic", .deleted, updating: .server)])

            // If server has topic checked out in a clean linked worktree, report .deleted with direct
            // delete disabled (canUpdateServer == false) and remoteWorktree.state == .clean so
            // Detach & Delete, Remove Worktree & Delete, and Restore on Mac are all available.
            let linked = box.url.deletingLastPathComponent().appending(path: "wt-topic")
            try box.git("worktree", "add", "-q", linked.path, "topic")
            let linkedPath = try box.git("-C", linked.path, "rev-parse", "--show-toplevel")
            let occupiedPlan = try await pair.branchPlan(afterDelete, agreed: preserved)
            #expect(occupiedPlan.reviews == [afterDelete.review("topic", .deleted, updating: .server,
                                                                remoteWorktree: GitOccupiedWorktree(path: linkedPath, state: .clean),
                                                                canUpdateMac: true, canUpdateServer: false)])
            // If Mac ALSO has an orphan linked worktree on topic while server's worktree is dirty,
            // neither side can update or detach -> .occupied with both worktrees and states.
            let macOrphan = mac.url.deletingLastPathComponent().appending(path: "wt-mac-topic")
            try mac.git("worktree", "add", "-q", "--orphan", "-b", "topic", macOrphan.path)
            let macOrphanPath = try mac.git("-C", macOrphan.path, "rev-parse", "--show-toplevel")
            try linked.appending(path: "uncommitted.txt").write("wip")
            let bothOccupiedPlan = try await pair.branchPlan(afterDelete, agreed: preserved)
            #expect(bothOccupiedPlan.reviews == [afterDelete.review("topic", .occupied,
                                                                    localWorktree: GitOccupiedWorktree(path: macOrphanPath, state: .unborn),
                                                                    remoteWorktree: GitOccupiedWorktree(path: linkedPath, state: .dirty),
                                                                    canUpdateMac: false, canUpdateServer: false)])
            try mac.git("worktree", "remove", "--force", macOrphan.path)
            try box.git("worktree", "remove", "--force", linked.path)

            // Deleting via deleteBranch backs up the tip and removes refs/heads/topic without touching index/HEAD.
            let indexBefore = try Data(contentsOf: box.url.appending(path: ".git/index"))
            try await pair.remote.deleteBranch(afterDelete.remote, incoming: afterDelete.local, name: "topic", tip: topicTip) {}
            #expect(try box.git("for-each-ref", "--format=%(refname)", "refs/heads/topic").isEmpty)
            #expect(try box.git("for-each-ref", "--format=%(objectname)", "refs/syncbar/backups/*/branches/topic") == topicTip)
            #expect(try Data(contentsOf: box.url.appending(path: ".git/index")) == indexBefore)

            // If surviving side moved ahead after the other deleted it, do NOT delete: copy new work back.
            try box.git("switch", "-q", "-c", "feature")
            try box.git("commit", "--allow-empty", "-m", "v1")
            try box.git("switch", "-q", "main")
            try await pair.syncBranches(pair.read()) {}
            let featureAgreed = try await pair.read().agreements()
            try mac.git("branch", "-D", "feature")
            try box.git("switch", "-q", "feature")
            try box.git("commit", "--allow-empty", "-m", "v2 on server")
            let v2 = try box.git("rev-parse", "HEAD")
            try box.git("switch", "-q", "main")
            let divergedDelete = try await pair.read()
            let updatedAgreed = divergedDelete.agreements(since: featureAgreed)
            #expect(updatedAgreed["feature"] == nil)
            let restorePlan = try await pair.branchPlan(divergedDelete, agreed: updatedAgreed)
            #expect(restorePlan.receive == ["feature": v2])
            #expect(restorePlan.reviews.isEmpty)
        }
    }

    @Test func deliveryReceiptSurvivesBackupPruningPackRefsAndStatusWhileRejectingSoftReset() async throws {
        try await withPair { mac, box in
            let pair = localPair(mac, box)
            // Plant 26 old packed backup groups on Mac so the staging transfer triggers
            // post-apply prune_backups() rewriting .git/packed-refs right after writing `delivered`.
            let head = try mac.git("rev-parse", "HEAD")
            let backupsDir = mac.url.appending(path: ".git/syncbar-backups")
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
                try mac.git("update-ref", "refs/syncbar/backups/\(bid)/head", head)
            }
            try mac.git("pack-refs", "--all")
            let packedBefore = try Data(contentsOf: mac.url.appending(path: ".git/packed-refs"))

            try box.git("update-index", "--chmod=+x", "file")
            let state = try await pair.read()
            let delivery = try #require(GitStageDelivery(fromMac: false, before: state.local.git, staged: state.remote.git))
            let record = GitHandoffRecord(
                handoff: GitHandoff(folderID: "docs", serverID: DemoScenario.serverID, path: "Repo"),
                access: GitHandoffAccess(target: SSHTarget(destination: "box"), localRoot: mac.url.path, remoteRoot: box.url.path),
                localIdentity: state.local.identity, remoteIdentity: state.remote.identity, baseline: state.local.git, delivery: delivery)
            try await pair.remote.transfer(state.remote, to: pair.local, expecting: state.local,
                                           baseline: record.baseline, operation: .stage(token: delivery.id)) {}
            // Confirm prune_backups actually rewrote packed-refs during the same apply call.
            #expect(try Data(contentsOf: mac.url.appending(path: ".git/packed-refs")) != packedBefore)

            // Simulate read-only/unrelated Git operations on Mac: index stat-cache refresh via git status + pack-refs.
            try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(5)], ofItemAtPath: mac.file.path)
            _ = try mac.git("status")
            try mac.git("pack-refs", "--all")

            try box.git("commit", "-m", "cart")
            let gap = try await pair.read()
            #expect(try gap.plan(since: record) == .compareCommit)
            #expect(try await pair.confirmedDelivery(gap, record: record, fromMac: false) == delivery)

            // Verify legacy v1 6-element stat receipts with stale packed-refs/index still validate
            // when HEAD and reflogs are untouched, and fail closed after a soft-reset ABA.
            let deliveredURL = backupsDir.appending(path: delivery.id).appending(path: "delivered")
            let savedV2 = try Data(contentsOf: deliveredURL)
            func statArray(_ relative: String) -> Any {
                var st = stat()
                let path = mac.url.appending(path: ".git/" + relative).path
                guard lstat(path, &st) == 0 else { return NSNull() }
                let mtime = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
                let ctime = Int64(st.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(st.st_ctimespec.tv_nsec)
                return [Int64(st.st_dev), UInt64(st.st_ino), Int64(st.st_mode), Int64(st.st_size), mtime, ctime]
            }
            let legacy: [Any] = [
                statArray("HEAD"), statArray("refs/heads/main"), [1, 2, 3, 4, 5, 6],
                statArray("logs/HEAD"), statArray("logs/refs/heads/main"), [7, 8, 9, 10, 11, 12],
            ]
            try JSONSerialization.data(withJSONObject: legacy).write(to: deliveredURL)
            #expect(try await pair.confirmedDelivery(gap, record: record, fromMac: false) == delivery)
            try savedV2.write(to: deliveredURL)

            // Disabling reflogs fails closed; non-boolean `always` stays accepted.
            try mac.git("config", "core.logAllRefUpdates", "false")
            #expect(try await pair.confirmedDelivery(gap, record: record, fromMac: false) == nil)
            try mac.git("config", "core.logAllRefUpdates", "always")
            #expect(try await pair.confirmedDelivery(gap, record: record, fromMac: false) == delivery)
            try mac.git("config", "--unset", "core.logAllRefUpdates")
            #expect(try await pair.confirmedDelivery(gap, record: record, fromMac: false) == delivery)

            // A soft-reset ABA appends to reflogs and immediately invalidates the receipt.
            try mac.git("fetch", "-q", "--no-tags", box.url.path, "main")
            try mac.git("reset", "--soft", gap.remote.git.revision.commit)
            try mac.git("reset", "--soft", gap.local.git.revision.commit)
            let reset = try await pair.read()
            #expect(reset == gap)
            #expect(try await pair.confirmedDelivery(reset, record: record, fromMac: false) == nil)
        }
    }

    @Test func deliveryReceiptRecoversMultiCommitFastForwardAndRejectsRewriteOrSoftReset() async throws {
        try await withPair { mac, box in
            let pair = localPair(mac, box)
            try box.git("update-index", "--chmod=+x", "file")
            let initial = try await pair.read()
            let delivery = try #require(GitStageDelivery(fromMac: false, before: initial.local.git, staged: initial.remote.git))
            let record = GitHandoffRecord(
                handoff: GitHandoff(folderID: "docs", serverID: DemoScenario.serverID, path: "Repo"),
                access: GitHandoffAccess(target: SSHTarget(destination: "box"), localRoot: mac.url.path, remoteRoot: box.url.path),
                localIdentity: initial.local.identity, remoteIdentity: initial.remote.identity, baseline: initial.local.git, delivery: delivery)
            try await pair.remote.transfer(initial.remote, to: pair.local, expecting: initial.local,
                                           baseline: record.baseline, operation: .stage(token: delivery.id)) {}

            // Sender commits the staged work AND keeps committing new changes (index & files both advance).
            try box.git("commit", "-m", "commit 1")
            for repo in [mac, box] {
                try repo.file.write("updated after commit 1")
                try repo.url.appending(path: "extra.txt").write("second commit")
            }
            try box.git("add", "file", "extra.txt")
            try box.git("commit", "-m", "commit 2")
            let targetTip = try box.git("rev-parse", "HEAD")

            let multi = try await pair.read()
            #expect(multi.local.git == delivery.staged)
            #expect(multi.local.git.index != multi.remote.git.index)
            #expect(try multi.plan(since: record) == .recoverDelivery)
            #expect(try await pair.confirmedDelivery(multi, record: record, fromMac: false, requireMatchingIndex: false) == delivery)

            // If sender instead rewrote history (not a fast-forward of delivery.staged.commit), refuse auto-recovery.
            try box.git("reset", "--hard", initial.local.git.revision.commit)
            try box.file.write("rewritten")
            try box.git("add", "file")
            try box.git("commit", "--amend", "-m", "rewritten base")
            for repo in [mac] { try repo.file.write("rewritten") }
            try FileManager.default.removeItem(at: mac.url.appending(path: "extra.txt"))
            let rewritten = try await pair.read()
            #expect(try await pair.confirmedDelivery(rewritten, record: record, fromMac: false, requireMatchingIndex: false) == nil)

            // Restore fast-forward tip on box and matching working files on Mac, then recover via apply_pack.
            try box.git("reset", "--hard", targetTip)
            try mac.file.write("updated after commit 1")
            try mac.url.appending(path: "extra.txt").write("second commit")
            let ready = try await pair.read()
            #expect(try ready.plan(since: record) == .recoverDelivery)
            let stagedIndex = try Data(contentsOf: mac.url.appending(path: ".git/index"))
            try await pair.remote.transfer(ready.remote, to: pair.local, expecting: ready.local,
                                           operation: .recover(delivery: delivery)) {}
            #expect(try mac.git("rev-parse", "HEAD") == targetTip)
            #expect(try await pair.read().common() == ready.remote.git)
            let backup = mac.url.appending(path: ".git/syncbar-backups/" + delivery.id)
            #expect(backup.appending(path: "consumed").text == targetTip)
            // Consumed receipt cannot be replayed even if Mac resets back to delivery.staged.
            try mac.git("reset", "--soft", initial.local.git.revision.commit)
            try stagedIndex.write(to: mac.url.appending(path: ".git/index"))
            let afterReset = try await pair.read()
            #expect(afterReset.local.git == delivery.staged)
            #expect(try await pair.confirmedDelivery(afterReset, record: record, fromMac: false, requireMatchingIndex: false) == nil)
            await #expect(throws: ActionError.self) {
                try await pair.remote.transfer(afterReset.remote, to: pair.local, expecting: afterReset.local,
                                               operation: .recover(delivery: delivery)) {}
            }
        }
    }

    @Test func mergedDeletedInactiveBranchesAutoDeleteWithBackupsWhileUnmergedAndOccupiedStayInReview() async throws {
        try await withPair { mac, box in
            let pair = localPair(mac, box)
            // 1. Branches merged into main (deleted in both directions) + clean & dirty worktree checkouts on box.
            try mac.git("branch", "merged-on-mac")
            try mac.git("branch", "merged-on-box")
            try mac.git("branch", "merged-clean-wt")
            try mac.git("branch", "merged-dirty-wt")
            // 2. Two distinct branches pointing at the SAME unmerged empty commit (must NOT mutually satisfy merged or patch-merged check).
            try mac.git("switch", "-q", "-c", "unmerged-a")
            try mac.git("commit", "--allow-empty", "-m", "unmerged work")
            try mac.git("branch", "unmerged-b")
            // 3. A branch merged into dev (not main), where dev advances in the same sync cycle.
            try mac.git("switch", "-q", "-c", "dev", "main")
            try mac.git("branch", "merged-into-dev")
            try mac.git("switch", "-q", "main")

            try await pair.syncBranches(pair.read()) {}
            let synced = try await pair.read()
            let agreed = synced.agreements()
            let cleanWtTip = try #require(synced.remote.branches["merged-clean-wt"])

            // Advance dev on Mac with a new commit after branching merged-into-dev.
            try mac.git("switch", "-q", "dev")
            try mac.git("commit", "--allow-empty", "-m", "dev ahead")
            let devTip = try mac.git("rev-parse", "HEAD")
            try mac.git("switch", "-q", "main")

            // Attach a clean linked worktree to merged-clean-wt and a dirty one to merged-dirty-wt on box.
            let cleanWT = box.url.deletingLastPathComponent().appending(path: "wt-merged-clean")
            try box.git("worktree", "add", "-q", cleanWT.path, "merged-clean-wt")
            let dirtyWT = box.url.deletingLastPathComponent().appending(path: "wt-merged-dirty")
            try box.git("worktree", "add", "-q", dirtyWT.path, "merged-dirty-wt")
            try dirtyWT.appending(path: "file").write("dirty local edit")
            let dirtyWTPath = try box.git("-C", dirtyWT.path, "rev-parse", "--show-toplevel")

            // Delete merged & unmerged branches on Mac, and merged-on-box on box.
            try mac.git("branch", "-d", "merged-on-mac")
            try mac.git("branch", "-d", "merged-clean-wt")
            try mac.git("branch", "-d", "merged-dirty-wt")
            try mac.git("branch", "-d", "merged-into-dev")
            try mac.git("branch", "-D", "unmerged-a")
            try mac.git("branch", "-D", "unmerged-b")
            try box.git("branch", "-d", "merged-on-box")

            let before = try await pair.read()
            let preserved = before.agreements(since: agreed)
            let result = try await pair.syncBranches(before, agreed: preserved) {}

            // Auto-deleted: merged-on-mac, merged-into-dev, and clean-worktree merged-clean-wt on box; merged-on-box on Mac.
            #expect(result.send == ["dev": devTip])
            #expect(Set(result.deleteRemote.keys) == ["merged-on-mac", "merged-clean-wt", "merged-into-dev"])
            #expect(Set(result.deleteLocal.keys) == ["merged-on-box"])
            #expect(try box.git("for-each-ref", "--format=%(refname)", "refs/heads/merged-on-mac").isEmpty)
            #expect(try box.git("for-each-ref", "--format=%(refname)", "refs/heads/merged-clean-wt").isEmpty)
            #expect(try box.git("for-each-ref", "--format=%(refname)", "refs/heads/merged-into-dev").isEmpty)
            #expect(try mac.git("for-each-ref", "--format=%(refname)", "refs/heads/merged-on-box").isEmpty)
            // The clean linked worktree was safely detached at its original commit with working files untouched.
            #expect(try box.git("-C", cleanWT.path, "rev-parse", "HEAD") == cleanWtTip)
            #expect(try box.git("-C", cleanWT.path, "status", "--porcelain").isEmpty)
            #expect(try box.git("worktree", "list", "--porcelain").contains("detached"))
            // Backups exist for all auto-deleted branches.
            let boxBackups = try box.git("for-each-ref", "--format=%(refname)", "refs/syncbar/backups")
            #expect(boxBackups.contains("/branches/merged-on-mac"))
            #expect(boxBackups.contains("/branches/merged-clean-wt"))
            #expect(boxBackups.contains("/branches/merged-into-dev"))
            let macBackups = try mac.git("for-each-ref", "--format=%(refname)", "refs/syncbar/backups")
            #expect(macBackups.contains("/branches/merged-on-box"))

            // Held in review: dirty occupied merged branch + both unmerged sibling branches.
            #expect(Set(result.reviews.map(\.name)) == ["merged-dirty-wt", "unmerged-a", "unmerged-b"])
            let dirtyReview = try #require(result.reviews.first { $0.name == "merged-dirty-wt" })
            #expect(dirtyReview.kind == .deleted)
            #expect(dirtyReview.mergeStatus == .ancestor)
            #expect(dirtyReview.canUpdateServer == false)
            #expect(dirtyReview.canDetachWorktree(on: .server) == false)
            #expect(dirtyReview.remoteOccupiedWorktree == dirtyWTPath)
            #expect(dirtyReview.remoteWorktree == GitOccupiedWorktree(path: dirtyWTPath, state: .dirty))
            #expect(dirtyWT.appending(path: "file").text == "dirty local edit")

            // Defense in depth: helper refuses deleteMergedBranches on an unmerged branch even if called directly.
            let after = try await pair.read()
            let unmergedTip = try #require(after.remote.branches["unmerged-a"])
            await #expect(throws: ActionError.self) {
                try await pair.remote.deleteMergedBranches(after.remote, incoming: after.local,
                                                           branches: ["unmerged-a": unmergedTip]) {}
            }
            #expect(try box.git("rev-parse", "unmerged-a") == unmergedTip)
            try box.git("worktree", "remove", "--force", cleanWT.path)
            try box.git("worktree", "remove", "--force", dirtyWT.path)
        }
    }

    @Test func squashAndRebaseMergedBranchesAutoDetachCleanWorktreesWhileProtectingDirtyAndLockedWorktrees() async throws {
        try await withPair { mac, box in
            let pair = localPair(mac, box)

            // 1. Single-commit squash-merged branch (like GitHub PR #48) in a clean linked worktree.
            try mac.git("switch", "-q", "-c", "fix/squash-one")
            try mac.url.appending(path: "one.txt").write("squash-one\n")
            try mac.git("add", "one.txt")
            try mac.git("commit", "-m", "fix one")
            let squashOneTip = try mac.git("rev-parse", "HEAD")

            // 2. Multi-commit squash-merged branch in a clean linked worktree.
            try mac.git("switch", "-q", "-c", "fix/squash-multi", "main")
            try mac.url.appending(path: "multi.txt").write("v1\n")
            try mac.git("add", "multi.txt")
            try mac.git("commit", "-m", "multi 1")
            try mac.url.appending(path: "multi.txt").write("v2\n")
            try mac.git("add", "multi.txt")
            try mac.git("commit", "-m", "multi 2")
            let squashMultiTip = try mac.git("rev-parse", "HEAD")

            // 3. Single-commit squash-merged branch in a LOCKED worktree on box (must stay in Review).
            try mac.git("switch", "-q", "-c", "fix/squash-locked", "main")
            try mac.url.appending(path: "locked.txt").write("locked\n")
            try mac.git("add", "locked.txt")
            try mac.git("commit", "-m", "locked fix")

            // 4. Real unmerged branch with non-empty file changes (must stay in Review).
            try mac.git("switch", "-q", "-c", "feat/real-unmerged", "main")
            try mac.url.appending(path: "unmerged.txt").write("keep me\n")
            try mac.git("add", "unmerged.txt")
            try mac.git("commit", "-m", "unmerged change")

            // Squash-merge 1, 2, and 3 into main on both devices so main matches cleanly.
            try mac.git("switch", "-q", "main")
            try mac.git("merge", "--squash", "-q", "fix/squash-one")
            try mac.git("commit", "-m", "fix one (#1)")
            try mac.git("merge", "--squash", "-q", "fix/squash-multi")
            try mac.git("commit", "-m", "multi (#2)")
            try mac.git("merge", "--squash", "-q", "fix/squash-locked")
            try mac.git("commit", "-m", "locked (#3)")
            for name in ["one.txt", "multi.txt", "locked.txt"] {
                try box.url.appending(path: name).write(try #require(mac.url.appending(path: name).text))
            }
            try box.git("fetch", "-q", "--no-tags", mac.url.path, "main")
            try box.git("reset", "--hard", "-q", try mac.git("rev-parse", "main"))

            // Sync all 4 feature branches onto box and record agreed tips.
            try await pair.syncBranches(pair.read()) {}
            let agreed = try await pair.read().agreements()

            // Check out clean worktrees for squash-one and squash-multi, plus a locked worktree for squash-locked.
            let wtOne = box.url.deletingLastPathComponent().appending(path: "wt-squash-one")
            let wtMulti = box.url.deletingLastPathComponent().appending(path: "wt-squash-multi")
            let wtLocked = box.url.deletingLastPathComponent().appending(path: "wt-squash-locked")
            try box.git("worktree", "add", "-q", wtOne.path, "fix/squash-one")
            try box.git("worktree", "add", "-q", wtMulti.path, "fix/squash-multi")
            try box.git("worktree", "add", "-q", wtLocked.path, "fix/squash-locked")
            try box.git("worktree", "lock", wtLocked.path)
            let wtLockedPath = try box.git("-C", wtLocked.path, "rev-parse", "--show-toplevel")

            // Delete all 4 branches on Mac (as happens after PR merges).
            for branch in ["fix/squash-one", "fix/squash-multi", "fix/squash-locked", "feat/real-unmerged"] {
                try mac.git("branch", "-D", branch)
            }

            let before = try await pair.read()
            let preserved = before.agreements(since: agreed)
            let result = try await pair.syncBranches(before, agreed: preserved) {}

            // Both clean squash-merged worktrees auto-detached and their branches auto-deleted with backups.
            #expect(Set(result.deleteRemote.keys) == ["fix/squash-one", "fix/squash-multi"])
            #expect(try box.git("for-each-ref", "--format=%(refname)", "refs/heads/fix/squash-one").isEmpty)
            #expect(try box.git("for-each-ref", "--format=%(refname)", "refs/heads/fix/squash-multi").isEmpty)
            #expect(try box.git("-C", wtOne.path, "rev-parse", "HEAD") == squashOneTip)
            #expect(try box.git("-C", wtMulti.path, "rev-parse", "HEAD") == squashMultiTip)
            #expect(try box.git("-C", wtOne.path, "status", "--porcelain").isEmpty)
            #expect(try box.git("-C", wtMulti.path, "status", "--porcelain").isEmpty)
            let backups = try box.git("for-each-ref", "--format=%(refname)", "refs/syncbar/backups")
            #expect(backups.contains("/branches/fix/squash-one"))
            #expect(backups.contains("/branches/fix/squash-multi"))

            // Locked squash-merged branch and unmerged branch stay in Review with accurate metadata.
            #expect(Set(result.reviews.map(\.name)) == ["fix/squash-locked", "feat/real-unmerged"])
            let lockedReview = try #require(result.reviews.first { $0.name == "fix/squash-locked" })
            #expect(lockedReview.kind == .deleted)
            #expect(lockedReview.mergeStatus == .patchMerged)
            #expect(lockedReview.remoteWorktree == GitOccupiedWorktree(path: wtLockedPath, state: .locked))
            #expect(lockedReview.canDetachWorktree(on: .server) == false)

            let unmergedReview = try #require(result.reviews.first { $0.name == "feat/real-unmerged" })
            #expect(unmergedReview.kind == .deleted)
            #expect(unmergedReview.mergeStatus == .unmerged)

            try box.git("worktree", "unlock", wtLocked.path)
            try box.git("worktree", "remove", "--force", wtOne.path)
            try box.git("worktree", "remove", "--force", wtMulti.path)
            try box.git("worktree", "remove", "--force", wtLocked.path)
        }
    }

    @Test func fastForwardAutoDetachesCleanAgreedWorktreeAndLeavesDirtyWorktreeUntouched() async throws {
        try await withPair { mac, box in
            let pair = localPair(mac, box)
            try mac.git("switch", "-q", "-c", "clean-ff")
            try mac.url.appending(path: "a.txt").write("a1\n")
            try mac.git("add", "a.txt")
            try mac.git("commit", "-m", "a1")
            let cleanV1 = try mac.git("rev-parse", "HEAD")

            try mac.git("switch", "-q", "-c", "dirty-ff", "main")
            try mac.url.appending(path: "b.txt").write("b1\n")
            try mac.git("add", "b.txt")
            try mac.git("commit", "-m", "b1")
            let dirtyV1 = try mac.git("rev-parse", "HEAD")
            try mac.git("switch", "-q", "main")

            try await pair.syncBranches(pair.read()) {}
            let agreed = try await pair.read().agreements()

            // Attach worktrees on box at the agreed tips: one clean, one dirty.
            let wtClean = box.url.deletingLastPathComponent().appending(path: "wt-clean-ff")
            let wtDirty = box.url.deletingLastPathComponent().appending(path: "wt-dirty-ff")
            try box.git("worktree", "add", "-q", wtClean.path, "clean-ff")
            try box.git("worktree", "add", "-q", wtDirty.path, "dirty-ff")
            try wtDirty.appending(path: "untracked.txt").write("local wip")
            let wtDirtyPath = try box.git("-C", wtDirty.path, "rev-parse", "--show-toplevel")

            // Advance both branches on Mac.
            try mac.git("switch", "-q", "clean-ff")
            try mac.url.appending(path: "a.txt").write("a2\n")
            try mac.git("add", "a.txt")
            try mac.git("commit", "-m", "a2")
            let cleanV2 = try mac.git("rev-parse", "HEAD")

            try mac.git("switch", "-q", "dirty-ff")
            try mac.url.appending(path: "b.txt").write("b2\n")
            try mac.git("add", "b.txt")
            try mac.git("commit", "-m", "b2")
            try mac.git("switch", "-q", "main")

            let before = try await pair.read()
            let result = try await pair.syncBranches(before, agreed: agreed) {}

            // clean-ff auto-detached wtClean at v1 and fast-forwarded refs/heads/clean-ff to v2.
            #expect(result.send == ["clean-ff": cleanV2])
            #expect(try box.git("rev-parse", "clean-ff") == cleanV2)
            #expect(try box.git("-C", wtClean.path, "rev-parse", "HEAD") == cleanV1)
            #expect(try box.git("-C", wtClean.path, "status", "--porcelain").isEmpty)
            #expect(wtClean.appending(path: "a.txt").text == "a1\n")
            #expect(try box.git("for-each-ref", "--format=%(objectname)", "refs/syncbar/backups/*/branches/clean-ff") == cleanV1)

            // dirty-ff stayed untouched in Review with dirty worktree state.
            #expect(try box.git("rev-parse", "dirty-ff") == dirtyV1)
            #expect(wtDirty.appending(path: "untracked.txt").text == "local wip")
            let review = try #require(result.reviews.first { $0.name == "dirty-ff" })
            #expect(review.kind == .occupied)
            #expect(review.remoteWorktree == GitOccupiedWorktree(path: wtDirtyPath, state: .dirty))
            #expect(review.canDetachWorktree(on: .server) == false)

            try box.git("worktree", "remove", "--force", wtClean.path)
            try box.git("worktree", "remove", "--force", wtDirty.path)
        }
    }
}

extension SyncSession {
    // Only substitute the SSH connection. Both helpers and both Syncthing daemons are real.
    func useLocalTestPeer() {
        runGitHandoff = { script, request, _, timeout in
            try await GitHandoffTransport.run(script: script, request: request, on: nil, timeout: timeout)
        }
        runGitFramed = { script, request, _, timeout in
            try await GitHandoffTransport.runFramed(script: script, request: request, on: nil, idleTimeout: timeout)
        }
        runGitStream = { script, senderRequest, _, makeReceiverRequest, _, timeout in
            try await GitHandoffTransport.stream(script: script, senderRequest: senderRequest, from: nil,
                                                 makeReceiverRequest: makeReceiverRequest, to: nil, idleTimeout: timeout)
        }
    }
}

extension GitHandoffGateTests {
    @Test func sessionEnrolsAnExistingPairMovesStagingAndStopsOnDivergence() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await connect(nodes, directory)
            defer { Task { await session.end() } }
            await session.useLocalTestPeer()
            let handoff = GitHandoff(folderID: "docs", serverID: box.id, path: "Repo")
            let memory = SessionStore(file: directory.appending(path: "memory.json"))
            for node in nodes { try await node.client.setIgnores("docs", ["/Repo/.git"]) }
            let a = try Checkout(at: mac.file("Docs/Repo"))
            let b = try Checkout(at: box.file("Docs/Repo"))
            try a.file.write("new staged work")
            try a.git("add", "file")
            try a.file.write("initial")
            for node in nodes { try await node.client.scan("docs") }
            try await eventually("the repositories are in sync") { (try? await session.handoffLocations(handoff)) != nil }
            await #expect(throws: ActionError.self) { try await session.enableGitHandoff(handoff) }
            #expect(memory.load().gitHandoffs.isEmpty)
            try a.git("add", "file")
            try await session.enableGitHandoff(handoff)
            try await session.wait("handoff is ready") { $0.gitHandoffs.first?.phase == .ready }
            let initial = try #require(memory.load().gitHandoffs.first)
            try a.git("switch", "-q", "-c", "offline")
            try a.git("commit", "--allow-empty", "-m", "before switching back")
            try a.git("switch", "-q", "main")
            try b.git("branch", "server")
            try await session.checkGitHandoff(handoff)
            #expect(await session.makeSnapshot().gitHandoffs.first?.phase == .ready)
            #expect(try b.git("rev-parse", "offline") == a.git("rev-parse", "offline"))
            #expect(try a.git("rev-parse", "server") == b.git("rev-parse", "server"))
            try a.file.write("only staged")
            try a.git("add", "file")
            try a.file.write("saved edits")
            try a.url.appending(path: "untracked").write("new work")
            try await mac.client.scan("docs")
            try await eventually("saved edits and untracked work arrive") {
                guard b.file.text == "saved edits", b.url.appending(path: "untracked").text == "new work" else { return false }
                return (try? await session.handoffAccess(handoff, installing: false)) != nil
            }
            try await eventually("the verified handoff completes after any rescans") {
                try await session.checkGitHandoff(handoff)
                let status = try #require(await session.makeSnapshot().gitHandoffs.first)
                try #require(status.phase != .blocked, "Blocked: \(status.message)")
                return status.phase == .ready
            }
            #expect(try b.git("show", ":file") == "only staged")
            #expect(b.file.text == "saved edits")
            let common = try #require(memory.load().gitHandoffs.first)
            #expect(common.baseline.index != initial.baseline.index)
            try a.git("commit", "-m", "mac")
            try b.git("commit", "-m", "box")
            let here = try a.git("rev-parse", "HEAD"), there = try b.git("rev-parse", "HEAD")
            try await session.checkGitHandoff(handoff)
            #expect(await session.makeSnapshot().gitHandoffs.first?.phase == .blocked)
            #expect(memory.load().gitHandoffs == [common])
            #expect(try a.git("rev-parse", "HEAD") == here)
            #expect(try b.git("rev-parse", "HEAD") == there)
            try await session.setIgnorePatterns("docs", ["!/Repo/.git/HEAD", "build"])
            #expect(try await mac.client.ignores("docs").ignore == ["/Repo/.git", "!/Repo/.git/HEAD", "build"])
            try await session.setIgnorePatterns("docs", [])
            try await session.disableGitHandoff(handoff)
            #expect(memory.load().gitHandoffs.isEmpty)
            for node in nodes { #expect(try await node.client.ignores("docs").ignore == ["/Repo/.git"]) }
        }
    }
}
