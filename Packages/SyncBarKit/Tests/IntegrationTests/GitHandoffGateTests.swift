import Foundation
import ServerSetup
import SyncthingKit
import Testing
@testable import SyncCore

@Suite(.enabled(if: syncthingBinary != nil))
struct GitHandoffGateTests {
    func connect(_ nodes: [LocalNode], _ directory: URL, login: @escaping @Sendable () async -> Void = {}) async throws -> SyncSession {
        let (mac, box) = (nodes[0], nodes[1])
        try await box.trust(mac)
        let session = SyncSession(host: NodeHost(node: mac), provisioner: NodeProvisioner(nodes: nodes, login: login),
                                  memoryFile: directory.appending(path: "memory.json"), watchesSystem: false)
        await session.setAttentive(true)
        try await session.wait("the Mac is ready") { $0.status == .setUp(.server) }
        try await session.addServer(ServerDraft(id: box.id, name: box.name, addresses: [box.address]))
        try await session.wait("the server is connected") { $0.status == .setUp(.folder) && $0.servers.first?.isConnected == true }
        try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id]))
        try await session.wait("everything is in sync") { $0.status == .upToDate }
        await session.remember(SSHTarget(destination: box.name), for: box.id)
        return session
    }

    @Test func refusesAThirdPeerEvenWhenOnlyTheServerKnowsAboutIt() async throws {
        try await Lab.run(["mac", "box", "third"]) { nodes, directory in
            let (mac, box, third) = (nodes[0], nodes[1], nodes[2])
            let session = try await connect(nodes, directory)
            defer { Task { await session.end() } }
            let handoff = GitHandoff(folderID: "docs", serverID: box.id, path: "Project")
            try await eventually("the initial pair is ready") { (try? await session.handoffLocations(handoff)) != nil }
            let local = try await mac.client.ignores("docs")
            let remote = try await box.client.ignores("docs")
            try await box.trust(third)
            try await box.client.patchFolder("docs", ["devices": .array(nodes.map { ["deviceID": .string($0.id.rawValue)] })])
            #expect(try await box.client.configuration().folders.first { $0.id == "docs" }?.devices.count == 3)
            await #expect(throws: ActionError.self) { try await session.handoffAccess(handoff, installing: true) }
            #expect(try await mac.client.ignores("docs") == local)
            #expect(try await box.client.ignores("docs") == remote)
        }
    }

    @Test func protectsOnlyOneCheckoutAndPreservesIncludedRules() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await connect(nodes, directory)
            defer { Task { await session.end() } }
            let handoff = GitHandoff(folderID: "docs", serverID: box.id, path: "Projects/Test Repo")
            let head = "Docs/Projects/Test Repo/.git/HEAD"
            let included = "(?d).cache\n!.gitignore\n"
            let original = ["#escape=\\", "// projects", "#include sync-ignore.txt"]
            try mac.file(head).write("initial")
            try mac.file("Docs/sync-ignore.txt").write(included)
            try await eventually("Git data and includes arrived") {
                box.file(head).text == "initial" && box.file("Docs/sync-ignore.txt").text == included
            }
            for node in nodes { try await node.client.setIgnores("docs", original) }
            try await eventually("the two-way folder is ready") { (try? await session.handoffLocations(handoff)) != nil }
            let access = try await session.handoffLocations(handoff)
            #expect(access.localRoot == mac.file("Docs").path)
            #expect(access.remoteRoot == box.file("Docs").path)
            await #expect(throws: ActionError.self) { try await session.handoffAccess(handoff, installing: false) }
            let stale = GitHandoffAccess(target: access.target, localRoot: access.localRoot, remoteRoot: access.remoteRoot + "/Old")
            await #expect(throws: ActionError.self) { try await session.handoffAccess(handoff, installing: true, expected: stale) }
            for node in nodes { #expect(try await node.client.ignores("docs").ignore == original) }

            #expect(try await session.handoffAccess(handoff, installing: true, expected: access) == access)
            try await eventually("both exclusions are active and rescans are done") {
                (try? await session.handoffAccess(handoff, installing: false)) == access
            }
            #expect(try await session.handoffAccess(handoff, installing: true) == access)
            for node in nodes {
                var expected = original
                expected.insert("/Projects/Test Repo/.git", at: 2)
                #expect(try await node.client.ignores("docs").ignore == expected)
                #expect(node.file("Docs/sync-ignore.txt").text == included)
                #expect(node.file(head).text == "initial")
            }
            try mac.file(head).write("local only")
            try box.file(head).write("remote only")
            try box.file("Docs/Projects/Test Repo/.gitignore").write("build")
            try mac.file("Docs/Projects/Other/.git/HEAD").write("other")
            try mac.file("Docs/Projects/Test Repo/.cache/test").write("cache")
            for node in nodes { try await node.client.scan("docs") }
            try await eventually("working files and sibling Git data still sync") {
                mac.file("Docs/Projects/Test Repo/.gitignore").text == "build" &&
                    box.file("Docs/Projects/Other/.git/HEAD").text == "other"
            }
            try await eventually("both peers agree there is no outstanding work") {
                (try? await session.handoffAccess(handoff, installing: false)) == access
            }
            #expect(mac.file(head).text == "local only")
            #expect(box.file(head).text == "remote only")
            #expect(!box.file("Docs/Projects/Test Repo/.cache/test").exists)
        }
    }

    @Test func rejectsWrongPeerConflictsAndPausesAndCanFinishPartialSetup() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            let session = try await connect(nodes, directory)
            defer { Task { await session.end() } }
            let handoff = GitHandoff(folderID: "docs", serverID: box.id, path: "")
            let original = try await mac.client.ignores("docs")
            let originalServer = try await box.client.ignores("docs")
            await session.remember(SSHTarget(destination: mac.name), for: box.id)
            await #expect(throws: ActionError.self) { try await session.handoffAccess(handoff, installing: true) }
            #expect(try await mac.client.ignores("docs") == original)
            await session.remember(SSHTarget(destination: box.name), for: box.id)

            let conflict = "Docs/.git/HEAD.sync-conflict-20261227-015512-ABCDEFG"
            try mac.file(conflict).write("both")
            try await eventually("the conflict copy is on both sides") { box.file(conflict).text == "both" }
            try await session.wait("the folder has finished syncing") { $0.status == .upToDate }
            let error = await #expect(throws: ActionError.self) { try await session.setAutomaticGitHandoff(folderID: "docs", enabled: true) }
            #expect(error?.message.contains("Git conflicts") == true)
            #expect(try await box.client.ignores("docs") == originalServer)
            await #expect(throws: ActionError.self) { try await session.handoffAccess(handoff, installing: true) }
            #expect(try await mac.client.ignores("docs") == original)
            try FileManager.default.removeItem(at: mac.file(conflict))
            try await eventually("the conflict is gone") { !box.file(conflict).exists }

            let protected = ["/.git", "// already protected"]
            let stale = try await box.client.ignores("docs")
            try await box.client.setIgnores("docs", protected)
            await #expect(throws: SyncthingError.self) {
                try await box.client.setIgnores("docs", ["*.tmp"], replacing: stale)
            }
            try await eventually("the folder is idle") { (try? await session.handoffLocations(handoff)) != nil }
            await #expect(throws: ActionError.self) { try await session.handoffAccess(handoff, installing: false) }
            #expect(try await box.client.ignores("docs").ignore == protected)
            #expect(try await mac.client.ignores("docs") == original)
            _ = try await session.handoffAccess(handoff, installing: true)
            try await eventually("the missing exclusion was added") { (try? await session.handoffAccess(handoff, installing: false)) != nil }
            #expect(try await box.client.ignores("docs").ignore == protected)
            #expect(try await mac.client.ignores("docs").ignore.first == "/.git")

            try await box.client.patchFolder("docs", ["paused": true])
            await #expect(throws: (any Error).self) { try await session.handoffAccess(handoff, installing: true) }
            #expect(try await box.client.configuration().folders.first { $0.id == "docs" }?.paused == true)
        }
    }
}
