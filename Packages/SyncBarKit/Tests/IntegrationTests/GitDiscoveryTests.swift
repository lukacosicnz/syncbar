import Foundation
import SyncthingKit
import Testing
@testable import SyncCore

struct GitDiscoveryTests {
    @Test func findsShareRootAndIndependentNestedCheckoutsButSkipsWorktreesAndDependencies() async throws {
        let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let root = temp.appending(path: "Test Projects")
        let repositories = ["", "A", "A/nested child", "B's $app", "vendor-tools"]
        for path in repositories {
            try root.appending(path: path).appending(path: ".git/HEAD").write("ref: refs/heads/main\n")
        }
        for path in [".git/modules", ".worktrees/test", ".claude/worktrees/test", ".stversions/A", "vendor/lib",
                     "node_modules/foo", "app/.build/checkouts/dep", "app/.swiftpm/checkouts/lib", "linked/sub", "api/real"] {
            try root.appending(path: path + "/.git/HEAD").write("ref: refs/heads/main\n")
        }
        try root.appending(path: "linked/.git").write("gitdir: ../.git/worktrees/linked")
        let outside = temp.appending(path: "outside")
        try outside.appending(path: ".git/HEAD").write("ref: refs/heads/main\n")
        try FileManager.default.createSymbolicLink(at: root.appending(path: "B"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "api/.git"), withDestinationURL: outside.appending(path: ".git"))
        try FileManager.default.createSymbolicLink(at: root.appending(path: "A/cycle"), withDestinationURL: root)
        #expect(try await GitDiscovery.paths(root: root.path, target: nil) == repositories)
        #expect(try String(contentsOf: root.appending(path: "linked/.git"), encoding: .utf8) == "gitdir: ../.git/worktrees/linked")
    }

    @Test func distinguishesAnEmptyShareFromAnUnsafeOrUnavailableRoot() async throws {
        let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        #expect(try await GitDiscovery.paths(root: temp.path, target: nil).isEmpty)
        let link = temp.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: temp)
        for path in [link.path, "/", ".", temp.appending(path: "unavailable").path] {
            await #expect(throws: ActionError.self) { try await GitDiscovery.paths(root: path, target: nil) }
        }
    }

    @Test(.enabled(if: syncthingBinary != nil))
    func eachDeviceMustIndexTheDirectoryEvenWhenItsFilesExistOnBothDisks() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await GitHandoffGateTests().connect(nodes, directory)
            defer { Task { await session.end() } }
            let path = "Apps/Checkout +; Demo"
            let name = "Docs/\(path)/readme"
            try mac.file(name).write("work")
            try await mac.client.scan("docs")
            try await eventually("the checkout directory is indexed on both devices") {
                guard box.file(name).text == "work" else { return false }
                return try await box.client.isIndexedDirectory(folder: "docs", path: path)
            }
            #expect(try await mac.client.isIndexedDirectory(folder: "docs", path: path))
            #expect(try await mac.client.isIndexedDirectory(folder: "docs", path: ""))
            #expect(try await !mac.client.isIndexedDirectory(folder: "docs", path: path + "/readme"))
            #expect(try await !mac.client.isIndexedDirectory(folder: "docs", path: "absent"))

            try await box.client.setIgnores("docs", ["/Apps"])
            try await box.client.scan("docs")
            try await eventually("the server marks the checkout ignored") {
                try await !box.client.isIndexedDirectory(folder: "docs", path: path)
            }
            #expect(try await mac.client.isIndexedDirectory(folder: "docs", path: path))
            #expect(box.file(name).text == "work")
        }
    }
}
