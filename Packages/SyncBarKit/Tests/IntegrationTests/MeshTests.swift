import Foundation
import ServerSetup
import SyncthingKit
import Testing
@testable import SyncCore

extension SyncSession {
    fileprivate func setAnswerTime(_ seconds: TimeInterval) { answerTime = seconds }
    fileprivate func setPatience(_ seconds: TimeInterval) { (standstills.shortPatience, standstills.patience) = (seconds, seconds) }
}

/// Three devices: this Mac, an own server, and a cloud server that must only ever hold encrypted data.
@Suite(.enabled(if: syncthingBinary != nil))
struct MeshTests {
    private func plainText(in directory: URL, _ needles: [String]) -> [String] {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return files.flatMap { file -> [String] in
            let content = (try? Data(contentsOf: file)) ?? Data()
            return needles.filter { file.path.contains($0) || content.range(of: Data($0.utf8)) != nil }
        }
    }

    private func meshSession(_ nodes: [LocalNode], _ directory: URL, isCloudSetUpByHand: Bool = false, login: @escaping @Sendable () async -> Void = {}) async throws -> SyncSession {
        let (mac, box, cloud) = (nodes[0], nodes[1], nodes[2])
        // What the app's server setup does on both servers.
        try await box.trust(mac, introducer: true)
        try await cloud.trust(mac, introducer: !isCloudSetUpByHand)
        let session = SyncSession(host: NodeHost(node: mac), provisioner: NodeProvisioner(nodes: nodes, login: login), memoryFile: directory.appending(path: "memory.json"), watchesSystem: false)
        await session.setAttentive(true)
        try await session.wait("the session finds the daemon") { $0.status == .setUp(.server) }
        try await session.addServer(ServerDraft(id: box.id, name: "box", addresses: [box.address]))
        try await session.addServer(ServerDraft(id: cloud.id, name: "cloud", addresses: [cloud.address], isUntrusted: true))
        try await session.wait("both servers are connected") { $0.servers.count == 2 && $0.servers.allSatisfy(\.isConnected) }
        await session.remember(SSHTarget(destination: "box"), for: box.id)
        if !isCloudSetUpByHand { await session.remember(SSHTarget(destination: "cloud"), for: cloud.id) }
        return session
    }

    @Test func threeWayMeshWithAnUntrustedServer() async throws {
        try await Lab.run(["mac", "box", "cloud"]) { nodes, directory in
            let (mac, box, cloud) = (nodes[0], nodes[1], nodes[2])
            let session = try await meshSession(nodes, directory)
            defer { Task { await session.end() } }

            try mac.file("Docs/TOPSECRET-name.txt").write("TOPSECRET-content")
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id, cloud.id]))
            let password = try #require(try await session.encryptionPassword("docs"))
            #expect(password.count == 35)
            try await eventually("the own server can read the file") { box.file("Docs/TOPSECRET-name.txt").text == "TOPSECRET-content" }
            let snapshot = try await session.wait("all three agree", within: 60) { $0.status == .upToDate && $0.servers.allSatisfy { $0.completion == 1 } }
            #expect(snapshot.folders[0].encryptedFor == [cloud.id])
            #expect(snapshot.servers.first { $0.id == cloud.id }?.isUntrusted == true)

            // The cloud server has the data, and it is unreadable.
            #expect(try await cloud.client.folderStatus("docs").globalFiles >= 1)
            #expect(try await cloud.client.configuration().folders.first?.type == "receiveencrypted")
            #expect(plainText(in: cloud.files, ["TOPSECRET", password]).isEmpty)
            #expect(plainText(in: cloud.home, ["TOPSECRET", password]).isEmpty, "not in its database or configuration either")

            // Both servers find each other without this Mac's help.
            try await eventually("the servers are connected to each other", within: 60) { await session.serverLinks().map(\.state) == [.connected] }
            for node in [mac, box] { #expect(try await node.client.configuration().devices.first { $0.deviceID == cloud.id }?.compression == "always") }
            await mac.stop()
            try box.file("Docs/while-mac-sleeps.txt").write("written on the server")
            try await eventually("the cloud server gets it from the own server") {
                let status = try await cloud.client.folderStatus("docs")
                return status.globalFiles >= 2 && status.needBytes == 0
            }
            #expect(plainText(in: cloud.files, ["while-mac-sleeps", "written on the server"]).isEmpty)

            // The own server goes away before the Mac returns. The file still arrives, by way of the cloud server.
            await box.stop()
            try await mac.start()
            try await eventually("the Mac gets it from the cloud server") { mac.file("Docs/while-mac-sleeps.txt").text == "written on the server" }
        }
    }

    /// The app can only log in to one of the servers. What has to happen on the other one is up to its owner.
    @Test func saysWhatIsMissingOnAServerItCannotLogInTo() async throws {
        try await Lab.run(["mac", "box", "cloud"]) { nodes, directory in
            let (mac, box, cloud) = (nodes[0], nodes[1], nodes[2])
            let session = try await meshSession(nodes, directory, isCloudSetUpByHand: true)
            defer { Task { await session.end() } }
            try mac.file("Docs/a.txt").write("a")
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id, cloud.id]))
            try await eventually("the cloud server's owner has to add the own server") { await session.serverLinks().map(\.state) == [.notApproved(by: cloud.id)] }

            // A login only counts for the server it leads to.
            await #expect(throws: ActionError.self) { try await session.setSSHTarget(SSHTarget(destination: "box"), for: cloud.id) }
            await #expect(throws: ServerSetupError.self) { try await session.setSSHTarget(SSHTarget(destination: "nowhere"), for: cloud.id) }
            #expect(await session.sshTarget(for: cloud.id) == nil)
            #expect(await session.health(of: cloud.id) == nil)
            try await session.setSSHTarget(SSHTarget(destination: "cloud"), for: cloud.id)
            #expect(await session.sshTarget(for: cloud.id) == SSHTarget(destination: "cloud"))
            #expect(await session.health(of: cloud.id) != nil)
            #expect(Set(await session.makeSnapshot().servers.filter(\.hasLogin).map(\.id)) == [box.id, cloud.id])
            try await session.setSSHTarget(nil, for: cloud.id)
            #expect(await session.makeSnapshot().servers.filter(\.hasLogin).map(\.id) == [box.id])
            #expect(await session.sshTarget(for: cloud.id) == nil)

            try await cloud.trust(box, autoAccept: false)
            try await eventually("and then to share the folder with it", within: 60) { await session.serverLinks().map(\.state) == [.notShared(by: cloud.id, folders: ["Docs"])] }

            try await cloud.client.patchFolder("docs", ["devices": .array([mac, box, cloud].map { ["deviceID": .string($0.id.rawValue)] })])
            try await eventually("they are connected") { await session.serverLinks().map(\.state) == [.connected] }
        }
    }

    /// The cloud server gets this Mac's version first and then doesn't accept the one that won. See `SyncSession.sendAgain`.
    @Test func anEncryptedCopyIsCorrectedAfterAConflict() async throws {
        try await Lab.run(["mac", "box", "cloud"]) { nodes, directory in
            let (mac, box, cloud) = (nodes[0], nodes[1], nodes[2])
            let session = try await meshSession(nodes, directory)
            defer { Task { await session.end() } }
            await session.setPatience(5)
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id, cloud.id]))
            try await eventually("the own server has the folder") { box.file("Docs/.stfolder").exists }
            try box.file("Docs/plan.txt").write("first")
            try await box.client.scan("docs")
            try await eventually("the file is here") { mac.file("Docs/plan.txt").exists }
            try await eventually("the servers are connected to each other", within: 60) { await session.serverLinks().map(\.state) == [.connected] }
            try await session.wait("all is quiet") { $0.status == .upToDate && $0.servers.allSatisfy { $0.isConnected && $0.pendingItems == 0 } }

            await box.stop()
            try mac.file("Docs/plan.txt").write("second, from the Mac")
            try await mac.client.scan("docs")
            try await session.wait("the cloud server has this version") { snapshot in snapshot.server(cloud.id)?.pendingItems == 0 && snapshot.server(box.id)?.isConnected == false && snapshot.activity.first?.path == "plan.txt" }
            try await Task.sleep(for: .seconds(1.1))
            try box.file("Docs/plan.txt").write("second, from the server and newer")
            try await box.start()
            try await session.wait("the server's version wins", within: 60) { _ in mac.file("Docs/plan.txt").text == "second, from the server and newer" }

            let stuck = try await session.wait("the cloud server keeps the other one", within: 60) { $0.problems.contains { if case .itemsNotTaken = $0 { true } else { false } } }
            #expect(stuck.importantProblems == [.itemsNotTaken(folderID: "docs", name: "Docs", serverID: cloud.id, serverName: "cloud", count: 1, isEncrypted: true)])
            #expect(stuck.status == .attention(count: 1))

            let conflict = try #require(try await session.conflicts().first)
            #expect(conflict.current.device == "box" && conflict.other.device != "box" && conflict.other.device != nil)
            try await session.sendAgain("docs", to: cloud.id)
            try await session.wait("it has been corrected") { $0.status == .upToDate && $0.server(cloud.id)?.pendingItems == 0 }
            #expect(mac.file("Docs/plan.txt").text == "second, from the server and newer")
            try await eventually("without anything new for the others") { box.file("Docs/plan.txt").text == "second, from the server and newer" }
        }
    }

    /// See `SyncthingClient.redial`: without a new connection, none of the files would arrive.
    @Test func anEncryptedCopyCanBeAddedWhileEveryoneIsConnected() async throws {
        try await Lab.run(["mac", "box", "cloud"]) { nodes, directory in
            let (mac, box, cloud) = (nodes[0], nodes[1], nodes[2])
            let session = try await meshSession(nodes, directory, isCloudSetUpByHand: true)
            defer { Task { await session.end() } }
            for number in 0..<30 { try mac.file("Docs/\(number).txt").write("file number \(number)") }
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id]))
            // Both servers know each other already, too.
            try await box.trust(cloud, autoAccept: false, untrusted: true)
            try await cloud.trust(box, autoAccept: false)
            try await eventually("all of them have several connections") {
                let counts = try await [mac.connections(with: cloud), box.connections(with: cloud)]
                return counts.allSatisfy { $0 >= 3 }
            }
            // In the first seconds, connections come and go. A new one would know the password.
            try await Task.sleep(for: .seconds(8))

            var draft = FolderDraft(try #require(await session.makeSnapshot().folder("docs")))
            draft.serverIDs = [box.id, cloud.id]
            try await session.updateFolder(draft)
            try await eventually("the cloud server has a complete copy", within: 50) {
                // It has to accept the folder first.
                guard let status = try? await cloud.client.folderStatus("docs") else { return false }
                return status.globalFiles >= 30 && status.needFiles == 0
            }
            #expect(plainText(in: cloud.files, ["file number"]).isEmpty)

            // One password for everything means only one thing to keep.
            #expect(await session.makeSnapshot().reusesPassword)
            try await session.addFolder(FolderDraft(id: "more", label: "More", path: mac.file("More").path, serverIDs: [cloud.id]))
            #expect(try await session.encryptionPassword("more") == session.encryptionPassword("docs"))
            // One that somebody else may know is left alone.
            try await session.addFolder(FolderDraft(id: "own", label: "Own", path: mac.file("Own").path, serverIDs: [cloud.id], encryptionPassword: "correct horse battery"))
            #expect(try await session.encryptionPassword("own") == "correct horse battery")

            // The same between the servers, while the Mac is away. The owner of the cloud server allowed that there.
            try await cloud.client.patchFolder("docs", ["devices": .array([mac, box, cloud].map { ["deviceID": .string($0.id.rawValue)] })])
            try await eventually("the servers sync with each other") { await session.serverLinks().map(\.state) == [.connected] }
            await mac.stop()
            for number in 30..<60 { try box.file("Docs/\(number).txt").write("file number \(number)") }
            try await eventually("the cloud server gets new files from the own server", within: 50) {
                // It has to accept the folder first.
                guard let status = try? await cloud.client.folderStatus("docs") else { return false }
                return status.globalFiles >= 60 && status.needFiles == 0
            }
        }
    }

    /// The Mac and the own server are gone. All that is left is the encrypted copy and the password.
    @Test func aNewMacRecoversEverythingFromTheUntrustedServer() async throws {
        try await Lab.run(["mac", "box", "cloud", "newmac"]) { nodes, directory in
            let (mac, box, cloud, newMac) = (nodes[0], nodes[1], nodes[2], nodes[3])
            let session = try await meshSession(nodes, directory)
            try mac.file("Docs/sub/letter.txt").write("dear reader")
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id, cloud.id]))
            try await session.wait("everything is stored", within: 60) { $0.status == .upToDate && $0.servers.allSatisfy { $0.completion == 1 } }
            let password = try #require(try await session.encryptionPassword("docs"))
            await session.end()
            await mac.stop()
            await box.stop()

            try await cloud.trust(newMac)
            // Sharing it with the new Mac is done on the server, where the folder has no password.
            let member = FolderConfiguration.Member(deviceID: newMac.id)
            let members = try #require(try await cloud.client.configuration().folders.first).devices + [member]
            try await cloud.client.patchFolder("docs", ["devices": .array(members.map(\.json))])

            let recovery = SyncSession(host: NodeHost(node: newMac), provisioner: NodeProvisioner(), memoryFile: nil, watchesSystem: false)
            defer { Task { await recovery.end() } }
            await recovery.setAttentive(true)
            try await recovery.wait("the new Mac is ready") { $0.status == .setUp(.server) }
            try await recovery.addServer(ServerDraft(id: cloud.id, name: "cloud", addresses: [cloud.address], isUntrusted: true))
            let offer = try #require(try await recovery.wait("the folder is offered") { !$0.requests.isEmpty }.requests.first)
            guard case .folder("docs", _, _, _, isEncrypted: true) = offer else { throw TimedOut(description: "unexpected offer \(offer)") }

            await #expect(throws: ActionError.self) { try await recovery.accept(offer, path: newMac.file("Docs").path) }
            try await recovery.accept(offer, path: newMac.file("Docs").path, password: password)
            try await eventually("the files are back, readable") { newMac.file("Docs/sub/letter.txt").text == "dear reader" }
        }
    }

    @Test func aWrongPasswordIsExplained() async throws {
        try await Lab.run(["mac", "box", "cloud"]) { nodes, directory in
            let (mac, box, cloud) = (nodes[0], nodes[1], nodes[2])
            let session = try await meshSession(nodes, directory)
            defer { Task { await session.end() } }
            try mac.file("Docs/a.txt").write("a")
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id, cloud.id], encryptionPassword: "first password"))
            try await session.wait("everything is stored", within: 60) { $0.status == .upToDate && $0.servers.allSatisfy { $0.completion == 1 } }

            var draft = FolderDraft(try #require(await session.makeSnapshot().folder("docs")))
            draft.encryptionPassword = "second password"
            await #expect(throws: ActionError.self, "changing it here would only break the connection") { try await session.updateFolder(draft) }

            // Someone changes it behind the app's back.
            let folder = try #require(try await mac.client.configuration().folders.first)
            let members = folder.devices.map { member in var member = member; if member.deviceID == cloud.id { member.encryptionPassword = "something else" }; return member }
            try await mac.client.patchFolder("docs", ["devices": .array(members.map(\.json))])
            try await session.wait("the mismatch is explained", within: 60) { snapshot in
                snapshot.problems.contains { if case .serverUnreachable(cloud.id, _, .encryptionMismatch, _) = $0 { true } else { false } }
            }
        }
    }

    /// A server that was removed, uninstalled and set up again still has the files, but knows nothing about them.
    /// The setup script puts them back into its settings, see `continue_old_copies`. (That would be no use with an
    /// encrypted copy: everything is sent again, and what's there ends up in conflict copies.)
    @Test func aCopyFromAnEarlierSetupIsUsedAgain() async throws {
        try await Lab.run(["mac", "before", "after"]) { nodes, directory in
            let (mac, before, after) = (nodes[0], nodes[1], nodes[2])
            try await before.trust(mac)
            try await after.trust(mac)
            let session = SyncSession(host: NodeHost(node: mac), provisioner: NodeProvisioner(nodes: nodes), memoryFile: directory.appending(path: "memory.json"), watchesSystem: false)
            await session.setAttentive(true)
            defer { Task { await session.end() } }
            try await session.wait("the session finds the daemon") { $0.status == .setUp(.server) }
            try await session.addServer(ServerDraft(id: before.id, name: "box", addresses: [before.address]))
            try FileManager.default.createDirectory(at: mac.file("Docs/sub"), withIntermediateDirectories: true)
            for name in ["a", "sub/b"] { try Data((0..<3_000_000).map { _ in UInt8.random(in: 0...255) }).write(to: mac.file("Docs/\(name).bin")) }
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [before.id]))
            try await session.wait("the server has a copy", within: 60) { $0.status == .upToDate }
            let copy = before.file("Docs")
            try await session.removeServer(before.id)
            await before.stop()
            try copy.appending(path: "new.txt").write("written while nobody was syncing")

            try after.cli("config", "folders", "add", "--id=docs", "--label=Docs", "--path=\(copy.path)")
            try await session.addServer(ServerDraft(id: after.id, name: "box", addresses: [after.address]))
            await session.remember(SSHTarget(destination: "after"), for: after.id)
            #expect(try await session.folders(on: after.id, mayAsk: false) == [ServerFolder(id: "docs", name: "Docs", path: copy.path)])
            let sent = try await mac.client.connections().total.outBytesTotal
            var draft = FolderDraft(try #require(await session.makeSnapshot().folder("docs")))
            draft.serverIDs = [after.id]
            try await session.updateFolder(draft)
            try await eventually("the new file arrives", within: 60) { mac.file("Docs/new.txt").exists }
            try await session.wait("both sides are the same again", within: 60) { $0.status == .upToDate && $0.servers.first?.completion == 1 }

            let sentAgain = try await mac.client.connections().total.outBytesTotal - sent
            #expect(sentAgain < 500_000, "the 6 MB that were there aren't sent again, but \(sentAgain) bytes were")
            #expect(try await after.client.configuration().folders.map(\.path) == [copy.path])
            #expect(try FileManager.default.contentsOfDirectory(atPath: after.files.path).isEmpty, "no second copy")
            #expect(try await session.conflicts().isEmpty)
        }
    }

    /// From the moment a folder is added until the server has everything, no snapshot may say otherwise.
    @Test func neverClaimsToBeDoneTooEarly() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            try await box.trust(mac)
            let session = SyncSession(host: NodeHost(node: mac), provisioner: NodeProvisioner(nodes: nodes), memoryFile: directory.appending(path: "memory.json"), watchesSystem: false)
            await session.setAttentive(true)
            defer { Task { await session.end() } }
            try await session.wait("the session finds the daemon") { $0.status == .setUp(.server) }
            try await session.addServer(ServerDraft(id: box.id, name: "box", addresses: [box.address]))
            try FileManager.default.createDirectory(at: mac.file("Docs/sub"), withIntermediateDirectories: true)
            for name in ["a", "sub/b"] { try Data((0..<3_000_000).map { _ in UInt8.random(in: 0...255) }).write(to: mac.file("Docs/\(name).bin")) }

            let history = Task {
                var seen: [String] = []
                for await snapshot in await session.snapshots() {
                    let hasEverything = box.file("Docs/a.bin").exists && box.file("Docs/sub/b.bin").exists
                    switch snapshot.status {
                    case .upToDate where !hasEverything, .paused, .attention: seen.append("\(snapshot.status) with \(snapshot.folders.map(\.state)), awaiting \(snapshot.folders.map(\.awaiting)), completion \(snapshot.servers.map(\.completion))")
                    case .upToDate: return seen
                    default: break
                    }
                }
                return seen
            }
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id]))
            let claims = await history.value
            #expect(claims.isEmpty, "\(claims.joined(separator: "\n"))")
        }
    }

    /// Syncthing on the server may leave it to its owner which folders to accept, and then it says nothing at all.
    @Test func noticesThatNobodyAcceptsAFolder() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            try await box.trust(mac, autoAccept: false)
            let session = SyncSession(host: NodeHost(node: mac), provisioner: NodeProvisioner(nodes: nodes), memoryFile: directory.appending(path: "memory.json"), watchesSystem: false)
            await session.setAttentive(true)
            await session.setAnswerTime(4)
            defer { Task { await session.end() } }
            try await session.wait("the session finds the daemon") { $0.status == .setUp(.server) }
            try await session.addServer(ServerDraft(id: box.id, name: "box", addresses: [box.address]))
            try await session.wait("the server is connected") { $0.servers.first?.isConnected == true }
            try mac.file("Docs/a.txt").write("a")
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id]))
            let waiting = await session.makeSnapshot()
            #expect(waiting.status == .scanning && waiting.folders[0].awaiting == [box.id])
            try await session.wait("the app says what is missing") { $0.problems == [.folderNotAccepted(folderID: "docs", name: "Docs", serverID: box.id, serverName: "box")] }

            // Its owner accepts it there.
            try box.cli("config", "folders", "add", "--id=docs", "--label=Docs", "--path=\(box.file("Docs").path)")
            try box.cli("config", "folders", "docs", "devices", "add", "--device-id=\(mac.id)")
            try await session.wait("it's synced") { $0.status == .upToDate && $0.problems.isEmpty }
            #expect(box.file("Docs/a.txt").exists)
        }
    }

    /// On a new Mac, say: the server has folders that nobody has shared with it yet.
    @Test func aFolderThatOnlyTheServerHasCanBeAdded() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            try await box.trust(mac)
            try box.file("Photos/a.txt").write("a")
            try box.cli("config", "folders", "add", "--id=photos", "--label=Photos", "--path=\(box.file("Photos").path)")
            let session = SyncSession(host: NodeHost(node: mac), provisioner: NodeProvisioner(nodes: nodes), memoryFile: directory.appending(path: "memory.json"), watchesSystem: false)
            await session.setAttentive(true)
            defer { Task { await session.end() } }
            try await session.wait("the session finds the daemon") { $0.status == .setUp(.server) }
            try await session.addServer(ServerDraft(id: box.id, name: "box", addresses: [box.address]))
            await session.remember(SSHTarget(destination: "box"), for: box.id)
            let snapshot = try await session.wait("the server is connected") { $0.servers.first?.isConnected == true }
            #expect(snapshot.requests.isEmpty, "the server doesn't offer it by itself")

            let folder = try #require(try await session.folders(on: box.id, mayAsk: false).first)
            try await session.accept(folder.offer(from: snapshot.servers[0]), path: mac.file("Photos").path)
            try await eventually("the files arrive") { mac.file("Photos/a.txt").text == "a" }
            try await session.wait("all is quiet") { $0.status == .upToDate && $0.folders.map(\.name) == ["Photos"] }
        }
    }

    @Test func leavingAnUntrustedServerIsUndoneEverywhereAndCanBeReversed() async throws {
        try await Lab.run(["mac", "box", "cloud"]) { nodes, directory in
            let (mac, box, cloud) = (nodes[0], nodes[1], nodes[2])
            let session = try await meshSession(nodes, directory)
            defer { Task { await session.end() } }
            try mac.file("Docs/a.txt").write("a")
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id, cloud.id]))
            try await eventually("the servers are connected to each other", within: 60) { await session.serverLinks().map(\.state) == [.connected] }
            let password = try await session.encryptionPassword("docs")

            var draft = FolderDraft(try #require(await session.makeSnapshot().folder("docs")))
            draft.serverIDs = [box.id]
            try await session.updateFolder(draft)
            let left = await session.memory.directShares
            #expect(try await box.client.configuration().folders.first?.devices.contains { $0.deviceID == cloud.id } == false, "the own server stops sending it there as well; still on record: \(left)")
            #expect(try await session.encryptionPassword("docs") == password, "still needed to read the copy that stays there")

            draft.serverIDs = [box.id, cloud.id]
            try await session.updateFolder(draft)
            #expect(try await session.encryptionPassword("docs") == password)
            try mac.file("Docs/b.txt").write("b")
            try await session.wait("sharing it again works with the same password", within: 60) { $0.status == .upToDate && $0.servers.allSatisfy { $0.isConnected && $0.completion == 1 } }
        }
    }

    /// Whoever is removed gets nothing more, from nobody.
    @Test func aRemovedServerIsLeftOutByTheOthers() async throws {
        try await Lab.run(["mac", "box", "cloud"]) { nodes, directory in
            let (mac, box, cloud) = (nodes[0], nodes[1], nodes[2])
            // The cloud server takes every folder that the box offers.
            try await cloud.trust(box)
            let session = try await meshSession(nodes, directory)
            defer { Task { await session.end() } }
            try mac.file("Docs/a.txt").write("a")
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id, cloud.id]))
            try await eventually("the servers are connected to each other", within: 60) { await session.serverLinks().map(\.state) == [.connected] }
            #expect(try await cloud.client.configuration().devices.first { $0.deviceID == box.id }?.autoAcceptFolders == true)

            try await session.removeServer(box.id, undoingSetUp: false)
            #expect(await session.memory.directShares.isEmpty)
            // The box still offers it, and would be let in again.
            try await Task.sleep(for: .seconds(3))
            let configuration = try await cloud.client.configuration()
            #expect(configuration.folders.first?.devices.contains { $0.deviceID == box.id } == false)
            #expect(configuration.devices.first { $0.deviceID == box.id }?.autoAcceptFolders == false)
            #expect(await session.makeSnapshot().servers.map(\.id) == [cloud.id])
        }
    }

    /// The same for a single folder.
    @Test func aServerThatLeavesAFolderIsLeftOutByTheOthers() async throws {
        try await Lab.run(["mac", "box", "cloud"]) { nodes, directory in
            let (mac, box, cloud) = (nodes[0], nodes[1], nodes[2])
            try await cloud.trust(box)
            let session = try await meshSession(nodes, directory)
            defer { Task { await session.end() } }
            for (id, name) in [("docs", "Docs"), ("pics", "Pics")] {
                try mac.file("\(name)/a.txt").write("a")
                try await session.addFolder(FolderDraft(id: id, label: name, path: mac.file(name).path, serverIDs: [box.id, cloud.id]))
            }
            try await eventually("the servers are connected to each other", within: 60) { await session.serverLinks().map(\.state) == [.connected] }

            var draft = FolderDraft(try #require(await session.makeSnapshot().folder("docs")))
            draft.serverIDs = [cloud.id]
            try await session.updateFolder(draft)
            try await eventually("both have been told") { await session.memory.unwantedShares.isEmpty }
            try await Task.sleep(for: .seconds(3))
            for (node, other) in [(cloud, box), (box, cloud)] {
                let folders = try await node.client.configuration().folders.filter { $0.devices.contains { $0.deviceID == other.id } }
                #expect(folders.map(\.id) == ["pics"], "\(node.name) with \(other.name)")
            }
            #expect(await session.memory.directShares.contains { $0.folder == "docs" } == false)
        }
    }

    /// The cloud server doesn't let the Mac introduce others, so nobody takes the share back but the app.
    @Test func aServerThatWasAwayIsToldLater() async throws {
        try await Lab.run(["mac", "box", "cloud"]) { nodes, directory in
            let (mac, box, cloud) = (nodes[0], nodes[1], nodes[2])
            let session = try await meshSession(nodes, directory, isCloudSetUpByHand: true)
            defer { Task { await session.end() } }
            await session.remember(SSHTarget(destination: "cloud"), for: cloud.id)
            try mac.file("Docs/a.txt").write("a")
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id, cloud.id]))
            try await eventually("the servers are connected to each other", within: 60) { await session.serverLinks().map(\.state) == [.connected] }
            #expect(try await cloud.client.configuration().folders.first?.devices.contains { $0.deviceID == box.id } == true)
            await cloud.stop()
            try await session.wait("the cloud server is missed") { $0.server(cloud.id)?.isConnected == false }

            var draft = FolderDraft(try #require(await session.makeSnapshot().folder("docs")))
            draft.serverIDs = [cloud.id]
            await #expect(throws: PartialSuccess(title: "This Mac doesn’t share the folder with box anymore", message: "But cloud still does, because SyncBar couldn’t log in there. It tries again the next time cloud connects. You can also remove box from the folder in Syncthing on cloud.")) {
                try await session.updateFolder(draft)
            }
            #expect(await session.memory.unwantedShares == [DirectShare(folder: "docs", on: cloud.id, with: box.id)])
            try await cloud.start()
            try await eventually("it has been told") { try await cloud.client.configuration().folders.first?.devices.contains { $0.deviceID == box.id } == false }
            try await eventually("nothing is left to do") { await session.memory.unwantedShares.isEmpty }
        }
    }

    /// The server is told to stop sharing a folder, which takes a moment, and the user shares it again meanwhile.
    @Test func sharingAgainWinsOverASeparationThatIsUnderWay() async throws {
        try await Lab.run(["mac", "box", "cloud"]) { nodes, directory in
            let (mac, box, cloud) = (nodes[0], nodes[1], nodes[2])
            let line = SlowLine()
            let session = try await meshSession(nodes, directory, isCloudSetUpByHand: true) { await line.wait() }
            defer { Task { await session.end() } }
            try await cloud.trust(box)
            try mac.file("Docs/a.txt").write("a")
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id, cloud.id]))
            @Sendable func isShared() async throws -> Bool { try await box.client.configuration().folders.first?.devices.contains { $0.deviceID == cloud.id } == true }
            try await eventually("the own server shares it with the cloud server", within: 60) { try await isShared() }

            await session.remember(SSHTarget(destination: "gone"), for: box.id)
            var draft = FolderDraft(try #require(await session.makeSnapshot().folder("docs")))
            draft.serverIDs = [box.id]
            await #expect(throws: PartialSuccess.self) { try await session.updateFolder(draft) }
            await line.slowDown(for: 7)
            await session.remember(SSHTarget(destination: "box"), for: box.id)
            try await eventually("the own server is about to be told") { await session.separating != nil }
            draft.serverIDs = [box.id, cloud.id]
            try await session.updateFolder(draft)
            try await eventually("the first message has arrived") { await session.separating == nil }
            try await eventually("but it's not the last word", within: 25) { try await isShared() }
        }
    }

    /// Two servers with encrypted copies can have a password each, if somebody has set that up in Syncthing.
    @Test func everyEncryptedCopyKeepsItsPassword() async throws {
        try await Lab.run(["mac", "box", "cloud", "vault"]) { nodes, directory in
            let (mac, box, cloud, vault) = (nodes[0], nodes[1], nodes[2], nodes[3])
            let session = try await meshSession(nodes, directory)
            defer { Task { await session.end() } }
            try await session.addServer(ServerDraft(id: vault.id, name: "vault", addresses: [vault.address], isUntrusted: true))
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id, cloud.id], encryptionPassword: "for the cloud"))
            try await eventually("the own server has the folder") { box.file("Docs/.stfolder").exists }
            var member = FolderConfiguration.Member(deviceID: vault.id)
            member.encryptionPassword = "for the vault"
            let members = try #require(try await mac.client.configuration().folders.first).devices + [member]
            try await mac.client.patchFolder("docs", ["devices": .array(members.map(\.json))])
            try await session.wait("the app knows") { $0.folder("docs")?.sharedWith.contains(vault.id) == true }

            for server in [cloud, vault] { try await session.connectServers(ServerLink(box.id, server.id, state: .unknown), targets: [:]) }
            let shares = try #require(try await box.client.configuration().folders.first).devices
            #expect(shares.first { $0.deviceID == cloud.id }?.encryptionPassword == "for the cloud")
            #expect(shares.first { $0.deviceID == vault.id }?.encryptionPassword == "for the vault")
        }
    }

    @Test func saysWhoStillSendsFilesToARemovedServer() async throws {
        try await Lab.run(["mac", "box", "cloud"]) { nodes, directory in
            let (mac, box, cloud) = (nodes[0], nodes[1], nodes[2])
            let session = try await meshSession(nodes, directory)
            defer { Task { await session.end() } }
            try mac.file("Docs/a.txt").write("a")
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id, cloud.id]))
            try await eventually("the servers are connected to each other", within: 60) { await session.serverLinks().map(\.state) == [.connected] }
            await session.remember(SSHTarget(destination: "gone"), for: box.id)
            // First from the folder only.
            var draft = FolderDraft(try #require(await session.makeSnapshot().folder("docs")))
            draft.serverIDs = [box.id]
            await #expect(throws: PartialSuccess(title: "This Mac doesn’t share the folder with cloud anymore", message: "But box still does, because SyncBar couldn’t log in there. It tries again the next time box connects. You can also remove cloud from the folder in Syncthing on box.")) {
                try await session.updateFolder(draft)
            }
            #expect(await session.makeSnapshot().folder("docs")?.sharedWith == [box.id], "done all the same")
            await #expect(throws: PartialSuccess(title: "This Mac doesn’t sync with “cloud” anymore", message: "But box may still do so, because SyncBar couldn’t log in there. It tries again the next time box connects. You can also remove “cloud” in Syncthing on box.")) {
                try await session.removeServer(cloud.id, undoingSetUp: false)
            }
            #expect(await session.makeSnapshot().servers.map(\.id) == [box.id], "removed all the same")

            // It works again.
            await session.remember(SSHTarget(destination: "box"), for: box.id)
            try await session.reconnect(box.id)
            try await eventually("the box has been told") { try await box.client.configuration().folders.first?.devices.contains { $0.deviceID == cloud.id } == false }
            try await eventually("nothing is left to do") { await session.memory.unwantedShares.isEmpty }
        }
    }

    /// Marking a server as untrusted makes Syncthing drop everything it shares with it unencrypted.
    @Test func anEncryptedFolderDoesNotPushOutReadableOnes() async throws {
        try await Lab.run(["mac", "box", "friend"]) { nodes, directory in
            let (mac, box, friend) = (nodes[0], nodes[1], nodes[2])
            try await box.trust(mac)
            // Somebody else keeps an encrypted copy of a folder on the same server.
            func vault(_ node: LocalNode, _ type: String, _ members: [FolderConfiguration.Member]) async throws {
                try await node.client.putFolder("vault", ["id": "vault", "label": "Vault", "path": .string(node.file("Vault").path), "type": .string(type), "devices": .array(members.map(\.json))])
            }
            var encrypted = FolderConfiguration.Member(deviceID: box.id)
            encrypted.encryptionPassword = "secret"
            try friend.file("Vault/v.txt").write("treasure")
            try await friend.trust(box, autoAccept: false, untrusted: true)
            try await vault(friend, "sendreceive", [.init(deviceID: friend.id), encrypted])
            try await box.trust(friend, autoAccept: false)
            try await vault(box, "receiveencrypted", [box.id, friend.id].map { .init(deviceID: $0) })
            try await eventually("the encrypted copy is complete") {
                let status = try await box.client.folderStatus("vault")
                return status.globalFiles >= 1 && status.needBytes == 0
            }

            let session = SyncSession(host: NodeHost(node: mac), provisioner: NodeProvisioner(nodes: nodes), memoryFile: nil, watchesSystem: false)
            defer { Task { await session.end() } }
            await session.setAttentive(true)
            try await session.wait("the session finds the daemon") { $0.status == .setUp(.server) }
            try await session.addServer(ServerDraft(id: box.id, name: "box", addresses: [box.address]))
            try mac.file("Docs/a.txt").write("a")
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id]))
            try await eventually("the folder is there") { box.file("Docs/a.txt").exists }

            try await vault(box, "receiveencrypted", [box.id, friend.id, mac.id].map { .init(deviceID: $0) })
            let offer = try #require(try await session.wait("the other one is offered") { !$0.requests.isEmpty }.requests.first)
            let error = await #expect(throws: ActionError.self) { try await session.accept(offer, path: mac.file("Vault").path, password: "secret") }
            #expect(error?.message.contains("“Docs”") == true)
            let configuration = try await mac.client.configuration()
            #expect(configuration.devices.first { $0.deviceID == box.id }?.untrusted == false)
            #expect(configuration.folders.map(\.id) == ["docs"] && configuration.folders[0].devices.contains { $0.deviceID == box.id })

            try await session.removeFolder("docs")
            try await session.accept(offer, path: mac.file("Vault").path, password: "secret")
            try await eventually("it's readable here") { mac.file("Vault/v.txt").text == "treasure" }
        }
    }

    /// The daemon enforces it too, but the interface should never even try.
    @Test func trustCannotChangeWhileFoldersAreShared() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            try await nodes[1].trust(nodes[0])
            let session = SyncSession(host: NodeHost(node: nodes[0]), provisioner: NodeProvisioner(), memoryFile: nil, watchesSystem: false)
            defer { Task { await session.end() } }
            try await session.wait("the session finds the daemon") { $0.status == .setUp(.server) }
            try await session.addServer(ServerDraft(id: nodes[1].id, name: "box", addresses: [nodes[1].address]))
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: nodes[0].file("Docs").path, serverIDs: [nodes[1].id]))
            // A folder ID comes from a server, too, and this one is an address within Syncthing: that of all its settings.
            await #expect(throws: SyncthingError.self) { try await session.addFolder(FolderDraft(id: "x/../..", label: "Photos", path: nodes[0].file("Photos").path, serverIDs: [nodes[1].id])) }
            #expect(await session.makeSnapshot().folders.map(\.id) == ["docs"])
            var draft = ServerDraft(try #require(await session.makeSnapshot().servers.first))
            draft.isUntrusted = true
            await #expect(throws: ActionError.self) { try await session.updateServer(draft) }
            try await session.removeFolder("docs")
            try await session.updateServer(draft)
            #expect(await session.makeSnapshot().servers.first?.isUntrusted == true)
        }
    }
}

/// A connection on which one login takes its time.
private actor SlowLine {
    private var delay: Double?
    func slowDown(for seconds: Double) { delay = seconds }
    func wait() async {
        guard let seconds = delay else { return }
        delay = nil
        try? await Task.sleep(for: .seconds(seconds))
    }
}
