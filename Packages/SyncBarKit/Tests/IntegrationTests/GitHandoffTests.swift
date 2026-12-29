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
            let occupied = try await pair.read()
            let partial = try await pair.syncBranches(occupied) {}
            #expect(partial.reviews == [occupied.review("topic", .occupied)])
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
