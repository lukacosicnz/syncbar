import Foundation
import Testing
@testable import SyncCore

extension Checkout {
    func registerChild(_ name: String, at tip: String) throws {
        // Real gitlink and manifest, no clone, no URL resolution.
        try git("config", "-f", ".gitmodules", "submodule.shop.path", name)
        try git("config", "-f", ".gitmodules", "submodule.shop.url", "https://example.invalid/never-fetch")
        try git("add", ".gitmodules")
        try git("update-index", "--add", "--cacheinfo", "160000", tip, name)
        try git("commit", "-m", "Register the existing storefront checkout")
    }
}

struct GitManagedSubmoduleTests {
    private let name = "stores/Shop Front"

    private func fixture(_ body: (Checkout, Checkout, Checkout, Checkout) async throws -> Void) async throws {
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let a = try Checkout(at: temp.appending(path: "mac")), b = try Checkout(at: temp.appending(path: "server"))
        let x = try Checkout(at: a.url.appending(path: name)), y = try Checkout(at: b.url.appending(path: name))
        for child in [x, y] {
            try child.git("switch", "-q", "-c", "feature")
            try child.git("commit", "--allow-empty", "-m", "child commit")
        }
        try a.registerChild(name, at: x.git("rev-parse", "HEAD"))
        try b.url.appending(path: ".gitmodules").write(try #require(a.url.appending(path: ".gitmodules").text))
        try await body(a, b, x, y)
    }

    private func managed(_ parent: Checkout, _ child: Checkout) async throws -> GitHandoffPeer {
        var peer = parent.peer
        peer.enrollments[name] = try await child.peer.inspect().identity
        return peer
    }

    @Test func parentTransfersOnlyItsGitlinkAndDoesNotMoveOrStageTheChild() async throws {
        try await fixture { a, b, x, y in
            let sender = try await managed(a, x), receiver = try await managed(b, y)
            let pin = try x.git("rev-parse", "HEAD")
            for repo in [a, b] { try repo.git("config", "submodule.recurse", "true") }
            for child in [x, y] {
                try child.git("commit", "--allow-empty", "-m", "newer than the parent pin")
                try child.file.write("work in the index")
                try child.git("add", "file")
                try child.file.write("more work")
                try child.url.appending(path: "notes").write("untracked")
            }
            let index = y.url.appending(path: ".git/index")
            let childBytes = try Data(contentsOf: index)
            let childState = try await y.peer.inspect()
            let source = try await sender.inspect(preflight: true)
            let destination = try await receiver.inspect()
            #expect(source.submodules == [name: pin])
            #expect(source.files == destination.files)
            try await sender.transfer(source, to: receiver, expecting: destination, baseline: destination.git) {}
            let result = try await receiver.inspect(preflight: true)
            #expect(result.git == source.git)
            #expect(result.submodules == source.submodules)
            #expect(try b.git("rev-parse", "HEAD:" + name) == pin)
            #expect(try b.git("ls-files", "--stage", "--", name).hasPrefix("160000 " + pin))
            #expect(try b.git("config", "--local", "--list").contains("submodule.shop.url") == false)
            #expect(!b.url.appending(path: ".git/modules").exists)
            #expect(try await y.peer.inspect() == childState)
            #expect(try Data(contentsOf: index) == childBytes)
            #expect(y.file.text == "more work")
            #expect(y.url.appending(path: "notes").text == "untracked")
            #expect(try y.git("show", ":file") == "work in the index")

            // Staging a newer pin in the opposite direction changes only
            // the parent index. Neither child is checked out by this step.
            let next = childState.git.revision.commit
            try b.git("update-index", "--cacheinfo", "160000", next, name)
            let staged = try await receiver.inspect()
            #expect(staged.git.index != result.git.index)
            try await receiver.transfer(staged, to: sender, expecting: source, baseline: source.git) {}
            #expect(try a.git("rev-parse", ":" + name) == next)
            #expect(try a.git("rev-parse", "HEAD:" + name) == pin)
            #expect(try await x.peer.inspect().git == childState.git)
            #expect(try Data(contentsOf: index) == childBytes)
        }
    }

    @Test func missingAuthorizationManifestOrCommitBlocksWithoutChangingEitherRepository() async throws {
        try await fixture { a, b, x, y in
            await #expect(throws: ActionError.self) { try await a.peer.inspect() }
            let sender = try await managed(a, x), receiver = try await managed(b, y)
            let source = try await sender.inspect()
            let before = try await receiver.inspect()
            let originalChild = try await y.peer.inspect()
            await #expect(throws: ActionError.self) {
                try await sender.transfer(source, to: b.peer, expecting: before, baseline: before.git) {}
            }
            try x.git("commit", "--allow-empty", "-m", "not on server")
            try a.git("update-index", "--cacheinfo", "160000", x.git("rev-parse", "HEAD"), name)
            let ahead = try await sender.inspect()
            let missing = await #expect(throws: ActionError.self) {
                try await sender.transfer(ahead, to: receiver, expecting: before, baseline: before.git) {}
            }
            #expect(missing?.retryable == true)
            #expect(try await receiver.inspect() == before)
            #expect(try await y.peer.inspect() == originalChild)
            #expect(!b.url.appending(path: ".git/syncbar-backups").exists)
            try a.git("config", "-f", ".gitmodules", "submodule.shop.path", "other")
            try a.git("add", ".gitmodules")
            await #expect(throws: ActionError.self) { try await sender.inspect() }
        }
    }

    @Test func everyLinkMustBeEnrolledAndParentFilesCannotOverlapAnEnrolledChild() async throws {
        try await fixture { a, _, x, _ in
            let peer = try await managed(a, x)
            let sibling = try Checkout(at: a.url.appending(path: "stores/admin"))
            try a.git("config", "-f", ".gitmodules", "submodule.admin.path", "stores/admin")
            try a.git("add", ".gitmodules")
            try a.git("update-index", "--add", "--cacheinfo", "160000", sibling.git("rev-parse", "HEAD"), "stores/admin")
            await #expect(throws: ActionError.self) { try await peer.inspect() }
            var both = peer
            both.enrollments["stores/admin"] = try await sibling.peer.inspect().identity
            #expect(try await both.inspect().submodules?.count == 2)

            // Replacing an enrolled child's link with a tracked path must
            // never make that checkout's files part of the parent's transfer.
            try a.git("update-index", "--force-remove", "--", "stores/admin")
            let blob = try a.git("rev-parse", "HEAD:file")
            try a.git("update-index", "--add", "--cacheinfo", "100644", blob, "stores/admin/file")
            await #expect(throws: ActionError.self) { try await both.inspect() }
        }
    }

    @Test func childReplacementBetweenExportAndApplyInvalidatesTheParent() async throws {
        try await fixture { a, b, x, y in
            let sender = try await managed(a, x), receiver = try await managed(b, y)
            let source = try await sender.inspect(), before = try await receiver.inspect()
            let childGit = y.url.appending(path: ".git")
            let saved = b.url.deletingLastPathComponent().appending(path: "saved-git")
            let bytes = try Data(contentsOf: b.url.appending(path: ".git/index"))
            await #expect(throws: ActionError.self) {
                try await sender.transfer(source, to: receiver, expecting: before, baseline: before.git) {
                    try FileManager.default.moveItem(at: childGit, to: saved)
                    try FileManager.default.copyItem(at: saved, to: childGit)
                }
            }
            #expect(saved.exists)
            #expect(try b.git("rev-parse", "HEAD") == before.git.revision.commit)
            #expect(try Data(contentsOf: b.url.appending(path: ".git/index")) == bytes)
            #expect(!b.url.appending(path: ".git/syncbar-backups/pending").exists)
        }
    }

    @Test func gitfilesAndSymlinksCannotStandInForAnEnrolledChild() async throws {
        try await fixture { a, _, x, _ in
            let peer = try await managed(a, x)
            let marker = x.url.appending(path: ".git")
            let saved = a.url.deletingLastPathComponent().appending(path: "elsewhere")
            try FileManager.default.moveItem(at: marker, to: saved)
            try marker.write("gitdir: \(saved.path)\n")
            await #expect(throws: ActionError.self) { try await peer.inspect() }
            try FileManager.default.removeItem(at: marker)
            try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: saved)
            await #expect(throws: ActionError.self) { try await peer.inspect() }
        }
    }
}
