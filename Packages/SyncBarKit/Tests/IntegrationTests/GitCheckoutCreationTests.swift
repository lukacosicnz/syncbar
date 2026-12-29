import Foundation
import Security
import ServerSetup
import Synchronization
import Testing
@testable import SyncCore

private final class Box<T: Sendable>: Sendable {
    private let value: Mutex<T>
    init(_ initial: T) { value = Mutex(initial) }
    func set(_ newValue: T) { value.withLock { $0 = newValue } }
    func get() -> T { value.withLock { $0 } }
}

struct GitCheckoutCreationTests {
    @Test func rejectsOverlappingTrackedTreesInEitherDirection() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try Checkout(at: root.appending(path: "a"))
        let b = root.appending(path: "b")
        try a.url.appending(path: "child/file").write("initial")
        try a.git("add", "child/file")
        try b.appending(path: "file").write("initial")
        let child = try Checkout(at: b.appending(path: "child"))
        let before = try await child.peer.inspect()
        // Same bytes, but the destination's child is its own checkout.
        await #expect(throws: ActionError.self) {
            try await a.peer.createCheckout(on: GitHandoffPeer(root: b.path, path: "")) { _ in }
        }
        #expect(!b.appending(path: ".git").exists)
        // Creating the child on the other machine would hide a staged file in its parent.
        await #expect(throws: ActionError.self) {
            try await child.peer.createCheckout(on: GitHandoffPeer(root: a.url.path, path: "child")) { _ in }
        }
        #expect(!a.url.appending(path: "child/.git").exists)
        #expect(try await child.peer.inspect() == before)
        #expect(try a.git("show", ":child/file") == "initial")
    }

    @Test func changedSourceOrCancelledApprovalDoesNotInstallGitData() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sender = try Checkout(at: root.appending(path: "source"), unborn: true)
        let receiver = Checkout(existing: root.appending(path: "target"))
        try receiver.file.write("initial")
        var senderPeer = sender.peer
        senderPeer.runStream = { script, request, senderTarget, makeReceiver, receiverTarget, timeout in
            let result = try await GitHandoffTransport.stream(script: script, senderRequest: request, from: senderTarget,
                                                              makeReceiverRequest: makeReceiver, to: receiverTarget, idleTimeout: timeout)
            let action = (try JSONSerialization.jsonObject(with: request) as? [String: Any])?["action"] as? String
            if action == "seedExportStream" && result.receiverResponse != nil {
                try sender.git("add", "file")
            }
            return result
        }
        await #expect(throws: ActionError.self) { try await senderPeer.createCheckout(on: receiver.peer) { _ in } }
        #expect(!receiver.url.appending(path: ".git").exists)
        let approvals = ApprovalCounter()
        await #expect(throws: GitHandoffWait.self) {
            try await sender.peer.createCheckout(on: receiver.peer) { _ in try await approvals.check() }
        }
        #expect(!receiver.url.appending(path: ".git").exists)
        #expect(receiver.file.text == "initial")
        let verified = try await sender.peer.createCheckout(on: receiver.peer) { _ in }
        #expect(try await receiver.peer.inspect(preflight: true).git == verified.git)
    }

    private actor ApprovalCounter {
        var count = 0
        func check() throws {
            count += 1
            if count == 2 { throw GitHandoffWait() }
        }
    }

    @Test func createsCheckoutLargerThan80MiBAndReusesWorkingTreeBlobs() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        // Part A: Working-tree blob reuse avoids re-sending large files Syncthing already delivered.
        let srcReuse = try Checkout(at: root.appending(path: "src-reuse"))
        let dstReuse = Checkout(existing: root.appending(path: "dst-reuse"))
        try dstReuse.file.write("initial")
        var rng = SystemRandomNumberGenerator()
        let tenMiB = Data((0..<(10 * 1024 * 1024 / 8)).flatMap { _ in withUnsafeBytes(of: rng.next()) { Array($0) } })
        try tenMiB.write(to: srcReuse.url.appending(path: "asset.bin"))
        try tenMiB.write(to: dstReuse.url.appending(path: "asset.bin"))
        try srcReuse.git("add", "asset.bin")
        try srcReuse.git("commit", "-m", "add large working asset")
        try srcReuse.git("switch", "-q", "-c", "inactive")
        try srcReuse.git("commit", "--allow-empty", "-m", "offline")
        try srcReuse.git("switch", "-q", "main")
        let reuseBytes = Box<Int64>(0)
        let verifiedReuse = try await srcReuse.peer.createCheckout(on: dstReuse.peer, onPackBytes: { reuseBytes.set($0) }) { _ in }
        #expect(reuseBytes.get() < 16 * 1024)
        #expect(try await dstReuse.peer.inspect(preflight: true).git == verifiedReuse.git)
        #expect(try dstReuse.git("rev-parse", "inactive") == srcReuse.git("rev-parse", "inactive"))
        try dstReuse.git("fsck", "--full", "--no-dangling")
        #expect(try Data(contentsOf: dstReuse.url.appending(path: "asset.bin")) == tenMiB)

        // Part B: Historical pack genuinely exceeding the old 80 MiB limit streams without cap.
        let srcBig = try Checkout(at: root.appending(path: "src-big"))
        let dstBig = Checkout(existing: root.appending(path: "dst-big"))
        try dstBig.file.write("initial")
        let blobPath = srcBig.url.appending(path: "history.bin")
        FileManager.default.createFile(atPath: blobPath.path, contents: nil)
        let fh = try FileHandle(forWritingTo: blobPath)
        // Write 85 MiB of uncompressible random bytes across 85 x 1 MiB chunks.
        let chunkCount = 85
        for _ in 0..<chunkCount {
            var buf = [UInt8](repeating: 0, count: 1024 * 1024)
            let status = SecRandomCopyBytes(kSecRandomDefault, buf.count, &buf)
            try #require(status == errSecSuccess)
            try fh.write(contentsOf: buf)
        }
        try fh.close()
        try srcBig.git("add", "history.bin")
        try srcBig.git("commit", "-m", "large historical asset")
        try srcBig.git("rm", "history.bin")
        try srcBig.git("commit", "-m", "remove from working tree")
        let bigBytes = Box<Int64>(0)
        let verifiedBig = try await srcBig.peer.createCheckout(on: dstBig.peer, onPackBytes: { bigBytes.set($0) }) { _ in }
        #expect(bigBytes.get() > 80 * 1024 * 1024)
        #expect(try await dstBig.peer.inspect(preflight: true).git == verifiedBig.git)
        #expect(try dstBig.git("rev-list", "--count", "HEAD") == "3")
        try dstBig.git("fsck", "--full", "--no-dangling")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SYNCBAR_TEST_GIT_SSH"] != nil))
    func createsCheckoutsBothWaysOverSSH() async throws {
        let target = SSHTarget(destination: try #require(ProcessInfo.processInfo.environment["SYNCBAR_TEST_GIT_SSH"]))
        let token = UUID().uuidString
        let localRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: token)
        defer { try? FileManager.default.removeItem(at: localRoot) }
        func fixture(_ action: String) async throws -> String {
            let script = #"""
            import json, os, shutil, subprocess, sys, uuid
            from pathlib import Path
            action, token = json.load(sys.stdin)
            root = Path.home().resolve() / ("syncbar-test-" + str(uuid.UUID(token)))
            env = dict(PATH="/usr/bin:/bin", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null")
            def git(repo, *args):
                return subprocess.check_output(["/usr/bin/git", "-c", "core.hooksPath=/dev/null", *args], cwd=root/repo, env=env)
            if action == "start":
                root.mkdir(mode=0o700)
                (root / "owner").write_text(token)
                for name in ["from mac", "from box"]:
                    (root / name).mkdir()
                    (root / name / "file").write_text("initial")
                git("from box","init","-q","--template=","-b","topic/wip")
                git("from box","add","file")
                (root / "from box/file").write_text("after staging")
                print(root)
            else:
                if root.is_symlink() or (root / "owner").read_text() != token:
                    sys.exit(1)
                if action == "verify":
                    assert git("from mac","show",":file") == b"staged"
                    assert (root / "from mac/file").read_text() == "initial"
                    assert not git("from mac","remote")
                    for repo in ["from mac","from box"]:
                        git(repo,"fsck","--full","--no-dangling")
                if action == "cleanup":
                    shutil.rmtree(root)
                print("ok")
            """#
            let data = try await GitHandoffTransport.run(script: script, request: JSONEncoder().encode([action, token]), on: target)
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        let mac = try Checkout(at: localRoot.appending(path: "from mac"))
        try mac.file.write("staged")
        try mac.git("add", "file")
        try mac.file.write("initial")
        let received = Checkout(existing: localRoot.appending(path: "from box"))
        try received.file.write("after staging")
        let remoteRoot = try await fixture("start")
        do {
            let access = GitHandoffAccess(target: target, localRoot: localRoot.path, remoteRoot: remoteRoot)
            let outgoing = GitHandoffPair(access, path: "from mac", run: GitHandoffTransport.run)
            let incoming = GitHandoffPair(access, path: "from box", run: GitHandoffTransport.run)
            let a = try await outgoing.local.createCheckout(on: outgoing.remote) { _ in }
            #expect(try await outgoing.read(preflight: true).common() == a.git)
            let b = try await incoming.remote.createCheckout(on: incoming.local) { _ in }
            #expect(try await incoming.read(preflight: true).common() == b.git)
            #expect(b.git.revision.commit.isEmpty)
            #expect(try received.git("branch", "--show-current") == "topic/wip")
            #expect(try received.git("show", ":file") == "initial")
            #expect(received.file.text == "after staging")
            #expect(try await fixture("verify") == "ok")
        } catch {
            _ = try await fixture("cleanup")
            throw error
        }
        _ = try await fixture("cleanup")
    }
}
