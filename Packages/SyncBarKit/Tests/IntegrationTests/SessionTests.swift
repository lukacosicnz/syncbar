import Foundation
import ServerSetup
import SyncthingKit
import Testing
@testable import SyncCore

@Suite(.enabled(if: syncthingBinary != nil))
struct SessionTests {
    /// A session for the first node, with the second one added as its server and one shared folder.
    private func connectedSession(_ nodes: [LocalNode], _ directory: URL, memory: URL? = nil) async throws -> SyncSession {
        try await nodes[1].trust(nodes[0])
        let session = SyncSession(host: NodeHost(node: nodes[0]), provisioner: NodeProvisioner(nodes: nodes), memoryFile: memory ?? directory.appending(path: "memory.json"), watchesSystem: false)
        await session.setAttentive(true)
        try await session.wait("the session finds the daemon") { $0.status == .setUp(.server) }
        try await session.addServer(ServerDraft(id: nodes[1].id, name: "box", addresses: [nodes[1].address]))
        try await session.wait("the server is connected") { $0.status == .setUp(.folder) && $0.servers.first?.isConnected == true }
        try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: nodes[0].file("Docs").path, serverIDs: [nodes[1].id]))
        try await session.wait("everything is in sync") { $0.status == .upToDate }
        return session
    }

    @Test func setsUpAFolderAndSyncsBothWays() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let session = try await connectedSession(nodes, directory)
            defer { Task { await session.end() } }

            try nodes[0].file("Docs/from-mac.txt").write("hello")
            try nodes[0].file("Docs/.DS_Store").write("junk")
            try await eventually("the server has the file") { nodes[1].file("Docs/from-mac.txt").text == "hello" }
            #expect(!nodes[1].file("Docs/.DS_Store").exists, "macOS clutter stays here")

            try nodes[1].file("Docs/sub/from-server.txt").write("hi")
            try await eventually("the Mac has the file") { nodes[0].file("Docs/sub/from-server.txt").text == "hi" }
            let snapshot = try await session.wait("both changes are listed") { Set($0.activity.map(\.path)).isSuperset(of: ["from-mac.txt", "sub/from-server.txt"]) && $0.status == .upToDate }
            #expect(snapshot.activity.first { $0.path == "sub/from-server.txt" }?.direction == .incoming)
            #expect(snapshot.activity.first { $0.path == "from-mac.txt" }?.direction == .outgoing)
            #expect(snapshot.folders.first?.totalFiles ?? 0 >= 2)
            #expect(snapshot.problems.isEmpty)
            #expect(await session.trafficHistory(days: 1).first?.upload ?? 0 > 0)

            try FileManager.default.removeItem(at: nodes[1].file("Docs/from-mac.txt"))
            try await eventually("the deletion arrives") { !nodes[0].file("Docs/from-mac.txt").exists }
            let last = try await session.wait("the deletion is listed") { $0.activity.first { $0.path == "from-mac.txt" }?.kind == .deleted }

            // Syncthing starts from nothing after a restart, the list doesn't.
            await session.end()
            await nodes[0].stop()
            try await nodes[0].start()
            let relaunched = SyncSession(host: NodeHost(node: nodes[0]), provisioner: NodeProvisioner(nodes: nodes), memoryFile: directory.appending(path: "memory.json"), watchesSystem: false)
            defer { Task { await relaunched.end() } }
            let restored = try await relaunched.wait("everything is as before") { $0.status == .upToDate }
            #expect(restored.activity.map(\.id).starts(with: last.activity.map(\.id)) && !last.activity.isEmpty)
        }
    }

    /// The server has as many connections as it wants, and doesn't know that they are all dead. By itself, it would take
    /// five minutes to notice.
    @Test func aServerThatHoldsOnToDeadConnectionsIsMadeToLetGo() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1]), proxy = LossyProxy(to: box.syncPort)
            defer { proxy.stop() }
            // The server can't call back, just as it can't find a Mac in a new network.
            try await box.client.putDevice(mac.id, ["deviceID": .string(mac.id.rawValue), "name": "mac", "addresses": ["tcp://127.0.0.1:1"], "autoAcceptFolders": true])
            let session = SyncSession(host: NodeHost(node: mac), provisioner: NodeProvisioner(nodes: nodes), memoryFile: directory.appending(path: "memory.json"), watchesSystem: false)
            defer { Task { await session.end() } }
            await session.setAttentive(true)
            try await session.wait("the session finds the daemon") { $0.status == .setUp(.server) }
            try await session.addServer(ServerDraft(id: box.id, name: "box", addresses: [proxy.address]))
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id]))
            try await session.wait("everything is in sync") { $0.status == .upToDate }
            try await eventually("all connections are made") { try await box.connections(with: mac) == 3 }

            proxy.loseConnections()
            try mac.file("Docs/new.txt").write("new")
            let snapshot = try await session.wait("it's clear what is wrong") { $0.servers.first?.link == .offline(.staleConnection) }
            #expect(snapshot.status == .connecting, "nothing to worry about")

            await session.remember(SSHTarget(destination: "box"), for: box.id)
            try await session.reconnect(box.id)
            try await session.wait("the server is back", within: 30) { $0.servers.first?.isConnected == true }
            try await eventually("the file arrives") { box.file("Docs/new.txt").text == "new" }
        }
    }

    @Test(arguments: [true, false]) func approvesThisMacOnAServerItCanLogInTo(_ isKnownButPaused: Bool) async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let (mac, box) = (nodes[0], nodes[1])
            if isKnownButPaused {
                try await box.trust(mac)
                try await box.client.pause(mac.id)
            }
            let session = SyncSession(host: NodeHost(node: mac), provisioner: NodeProvisioner(nodes: nodes), memoryFile: directory.appending(path: "memory.json"), watchesSystem: false)
            defer { Task { await session.end() } }
            await session.setAttentive(true)
            try await session.wait("the session finds the daemon") { $0.status == .setUp(.server) }
            try await session.addServer(ServerDraft(id: box.id, name: "box", addresses: [box.address]))
            try mac.file("Docs/a.txt").write("a")
            try await session.addFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [box.id]))
            try await session.wait("it's clear what is missing") { $0.servers.first?.link == .offline(.notAccepted) }

            await #expect(throws: ActionError.self) { try await session.approveThisMac(on: box.id) }
            await session.remember(SSHTarget(destination: "box"), for: box.id)
            try await session.approveThisMac(on: box.id)
            try await eventually("the file arrives") { box.file("Docs/a.txt").text == "a" }
            try await session.wait("everything is in sync") { $0.status == .upToDate }
        }
    }

    /// The server was reinstalled, so it has a new device ID.
    @Test func noticesAnotherDeviceAtTheAddress() async throws {
        try await Lab.run(["mac", "box", "other"]) { nodes, directory in
            let session = SyncSession(host: NodeHost(node: nodes[0]), provisioner: NodeProvisioner(nodes: nodes), memoryFile: directory.appending(path: "memory.json"), watchesSystem: false)
            defer { Task { await session.end() } }
            await session.setAttentive(true)
            try await session.wait("the session finds the daemon") { $0.status == .setUp(.server) }
            try await session.addServer(ServerDraft(id: nodes[1].id, name: "box", addresses: [nodes[2].address]))
            try await session.wait("it's clear what is wrong") { $0.servers.first?.link == .offline(.wrongDevice) }
        }
    }

    /// After being turned away a few times, Syncthing waits for five minutes before it tries again.
    @Test func noticesSoonThatAServerHasApprovedThisMac() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let session = SyncSession(host: NodeHost(node: nodes[0]), provisioner: NodeProvisioner(nodes: nodes), memoryFile: directory.appending(path: "memory.json"), watchesSystem: false)
            defer { Task { await session.end() } }
            await session.setAttentive(true)
            try await session.wait("the session finds the daemon") { $0.status == .setUp(.server) }
            try await session.addServer(ServerDraft(id: nodes[1].id, name: "box", addresses: [nodes[1].address]))
            try await session.wait("it's clear what is missing") { $0.servers.first?.link == .offline(.notAccepted) }
            try await Task.sleep(for: .seconds(8))
            try await nodes[1].trust(nodes[0], autoAccept: false)
            // The server must not call back, or this would prove nothing.
            try await nodes[1].client.putDevice(nodes[0].id, ["deviceID": .string(nodes[0].id.rawValue), "name": "mac", "addresses": ["tcp://127.0.0.1:1"]])
            try await session.wait("the approval is noticed", within: 25) { $0.servers.first?.isConnected == true }
        }
    }

    /// Syncthing doesn't report progress inside a file it is sending. The app has to work it out.
    @Test func measuresABigUploadAndEstimatesTheTimeLeft() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let session = try await connectedSession(nodes, directory)
            defer { Task { await session.end() } }
            // Loopback counts as a local network, where limits only apply when asked for. 3000 KiB/s, 45 MB: ~15 s.
            var options = try #require(await session.makeSnapshot().options)
            options.limits = SpeedLimits(upload: 3000, includeLocalNetwork: true)
            try await session.setEngineOptions(options)

            var bytes = Data(count: 45_000_000)
            bytes.withUnsafeMutableBytes { buffer in arc4random_buf(buffer.baseAddress!, buffer.count) }
            try bytes.write(to: nodes[0].file("Docs/big.bin"))

            let early = try await session.wait("an estimate appears") { $0.status == .syncing && $0.transfer.timeRemaining != nil }
            #expect(early.transfer.uploadRemaining > 5_000_000)
            #expect(early.transfer.downloadRemaining == 0)
            let half = try await session.wait("it is half done") { ($0.transfer.progress ?? 0) > 0.5 }
            #expect((half.transfer.timeRemaining ?? 0) > 1 && (half.transfer.timeRemaining ?? 0) < 14, "\(String(describing: half.transfer.timeRemaining))")
            #expect(half.transfer.uploadRate > 1_500_000 && half.transfer.uploadRate < 5_000_000, "\(half.transfer.uploadRate)")
            #expect(half.servers[0].uploadRate > 1_000_000)
            #expect(half.headline.hasPrefix("Syncing "))
            let done = try await session.wait("it is finished", within: 60) { $0.status == .upToDate }
            #expect(done.transfer.bytesRemaining == 0 && done.transfer.progress == nil)
            try await session.wait("the speed is gone as well", within: 8) { $0.transfer.uploadRate == 0 && $0.servers[0].uploadRate == 0 }
            #expect(try Data(contentsOf: nodes[1].file("Docs/big.bin")) == bytes)
        }
    }

    @Test func pausingIsRememberedAcrossARelaunch() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let first = try await connectedSession(nodes, directory)
            try await first.pause(until: nil)
            try await first.wait("it is paused") { $0.status == .paused(PauseState(reason: .user)) }
            try nodes[0].file("Docs/later.txt").write("later")
            await first.end()

            let second = SyncSession(host: NodeHost(node: nodes[0]), provisioner: NodeProvisioner(), memoryFile: directory.appending(path: "memory.json"), watchesSystem: false)
            defer { Task { await second.end() } }
            await second.setAttentive(true)
            let snapshot = try await second.wait("the new session knows about the pause") { $0.engine.isRunning && $0.pause != nil }
            #expect(snapshot.status == .paused(PauseState(reason: .user)))
            #expect(!nodes[1].file("Docs/later.txt").exists)
            try await second.resume()
            try await eventually("the file arrives after resuming") { nodes[1].file("Docs/later.txt").exists }
            try await second.wait("all is well") { $0.status == .upToDate && $0.pause == nil }
        }
    }

    @Test func aTimedPauseEndsByItself() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let session = try await connectedSession(nodes, directory)
            defer { Task { await session.end() } }
            try await session.pause(until: .now + 3)
            try await session.wait("it is paused") { $0.pause?.until != nil && $0.servers[0].isPaused }
            try await session.wait("it resumes", within: 25) { $0.pause == nil && $0.servers[0].isConnected }
        }
    }

    @Test func automaticPausesCanBeOverriddenAndAreUndoneOnQuit() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let session = try await connectedSession(nodes, directory)
            defer { Task { await session.end() } }
            var settings = AppSettings()
            settings.pausesOnBattery = true
            await session.apply(settings)
            var battery = SystemConditions()
            battery.isOnBattery = true

            await session.handle(.conditions(battery))
            try await session.wait("the battery pauses it") { $0.status == .paused(PauseState(reason: .battery)) && $0.servers[0].isPaused }
            try await session.resume()
            try await session.wait("the user wins") { $0.pause == nil && $0.servers[0].isConnected }
            await session.applyPolicies()
            #expect(await session.makeSnapshot().pause == nil, "and keeps winning")

            await session.handle(.conditions(SystemConditions()))
            await session.handle(.conditions(battery))
            try await session.wait("unplugging again pauses again") { $0.pause?.reason == .battery && $0.servers[0].isPaused }
            await session.prepareToQuit()
            #expect(try await nodes[0].client.configuration().devices.allSatisfy { !$0.paused }, "without the app nobody would resume")
        }
    }

    @Test func slowModeReplacesTheLimitsAndPutsThemBack() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let session = try await connectedSession(nodes, directory)
            defer { Task { await session.end() } }
            try await session.setLimits(SpeedLimits(download: 7000, upload: 6000))
            var settings = AppSettings()
            settings.slowMode.isOn = true
            settings.slowMode.limits = SpeedLimits(download: 100, upload: 50)
            await session.apply(settings)
            var options = try await nodes[0].client.configuration().options
            #expect(options.maxRecvKbps == 100 && options.maxSendKbps == 50)
            settings.slowMode.isOn = false
            await session.apply(settings)
            options = try await nodes[0].client.configuration().options
            #expect(options.maxRecvKbps == 7000 && options.maxSendKbps == 6000)
        }
    }

    @Test func followsTheDaemonThroughStopsCrashesAndRestarts() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let session = try await connectedSession(nodes, directory)
            defer { Task { await session.end() } }

            try await session.stopEngine()
            try await session.wait("it is stopped") { $0.status == .stopped && $0.servers[0].isConnected == false }
            try await session.startEngine()
            try await session.wait("it is back") { $0.status == .upToDate }

            // Event numbers start over with every run. Changes must still be noticed afterwards.
            try nodes[0].file("Docs/after-restart.txt").write("x")
            try await session.wait("changes after a restart are listed") { $0.activity.contains { $0.path == "after-restart.txt" } }

            await nodes[0].stop(SIGKILL)
            try await session.wait("a crash is noticed", within: 10) { $0.status == .stopped }
            try await nodes[0].start()
            try await session.wait("a daemon started by someone else is picked up") { $0.status == .upToDate }

            await nodes[1].stop()
            // The reason is only known once Syncthing has tried to connect again.
            let offline = try await session.wait("the server is missed, and why", within: 45) { if case .offline(.connectionRefused) = $0.servers[0].link { $0.status == .serverOffline } else { false } }
            #expect(offline.problems.count == 1 && offline.importantProblems.isEmpty, "a server that is off is no alarm")
            try await nodes[1].start()
            try await session.wait("the server is back") { $0.status == .upToDate }
        }
    }

    @Test func explainsAndRepairsBrokenFolders() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let session = try await connectedSession(nodes, directory)
            defer { Task { await session.end() } }
            let folder = nodes[0].file("Docs"), moved = nodes[0].file("Moved")
            try nodes[0].file("Docs/keep.txt").write("keep")
            try await eventually("the file is synced") { nodes[1].file("Docs/keep.txt").exists }

            try FileManager.default.moveItem(at: folder, to: moved)
            try await session.rescan(folderID: "docs")
            let missing = try await session.wait("the missing folder is a problem") { $0.problems.contains { if case .folderFailed(_, _, _, .missing(nil)) = $0 { true } else { false } } }
            #expect(missing.status == .attention(count: 1))
            try await session.moveFolder("docs", to: moved.path)
            try await session.wait("the new place works") { $0.status == .upToDate && $0.folders[0].path == moved.path }
            #expect(nodes[1].file("Docs/keep.txt").exists, "the server's copy was never in danger")

            try FileManager.default.removeItem(at: moved.appending(path: ".stfolder"))
            try await session.rescan(folderID: "docs")
            try await session.wait("the missing marker is a problem") { $0.problems.contains { if case .folderFailed(_, _, _, .markerMissing) = $0 { true } else { false } } }
            try await session.restoreMarker("docs")
            try await session.wait("the marker is back") { $0.status == .upToDate }

            await #expect(throws: ActionError("“[bad” isn’t a valid pattern.")) { try await session.setIgnorePatterns("docs", ["[bad"]) }
            try await session.wait("a refused pattern does no harm") { $0.status == .upToDate }
            #expect(try await session.ignorePatterns("docs") == IgnorePreset.macOS.patterns)

            try nodes[0].file("Moved/locked.txt").write("secret")
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: nodes[0].file("Moved/locked.txt").path)
            try await session.rescan(folderID: "docs")
            try await session.wait("an unreadable file is reported") { $0.problems.contains { if case .filesFailed(_, _, 1, _) = $0 { true } else { false } } }
            #expect(try await session.failedItems(nil).first?.reason == "Permission denied.")
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: nodes[0].file("Moved/locked.txt").path)
            try await session.rescan(folderID: "docs")
            try await session.wait("and forgotten once it can be read") { $0.status == .upToDate }
        }
    }

    @Test func gitPresetLeavesRepositoryDataLocalAndSyncsSourceFiles() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let session = try await connectedSession(nodes, directory)
            defer { Task { await session.end() } }
            let patterns = IgnorePreset.allCases.filter(IgnorePreset.suggested.contains).flatMap(\.patterns)
            try await session.setIgnorePatterns("docs", patterns)
            try await nodes[1].client.setIgnores("docs", patterns)
            for node in nodes {
                try node.file("Docs/project/.git/refs/stash").write(node.name)
                try node.file("Docs/project/worktree/.git").write(node.name)
                try node.file("Docs/project/\(node.name).swift").write("source")
                try await node.client.scan("docs")
            }
            try nodes[0].file("Docs/project/.gitignore").write("build")
            try await eventually("source files and .gitignore arrive") {
                nodes[1].file("Docs/project/.gitignore").text == "build" && nodes[0].file("Docs/project/box.swift").exists && nodes[1].file("Docs/project/mac.swift").exists
            }
            try await session.wait("the folder is up to date") { $0.status == .upToDate }
            for node in nodes {
                #expect(node.file("Docs/project/.git/refs/stash").text == node.name)
                #expect(node.file("Docs/project/worktree/.git").text == node.name)
            }
            #expect(try await session.conflicts().isEmpty)
        }
    }

    @Test func excludingAnExistingRepositoryKeepsLocalCopiesOnBothDevices() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let session = try await connectedSession(nodes, directory)
            defer { Task { await session.end() } }
            let path = "Apps/Project A/.git/refs/stash"
            let copy = path + ".sync-conflict-20261225-101500-CLV65TA"
            try nodes[0].file("Docs/\(path)").write("stash")
            try nodes[0].file("Docs/\(copy)").write("recoverable")
            try nodes[0].file("Docs/Apps/Project A/main.swift").write("shared")
            try await eventually("the repository arrives on the server") {
                nodes[1].file("Docs/\(copy)").exists && nodes[1].file("Docs/\(path)").exists && nodes[1].file("Docs/Apps/Project A/main.swift").exists
            }
            let conflict = try #require(try await session.conflicts().first)
            await #expect(throws: ActionError.self) { try await session.resolve(conflict, .keepCurrent) }
            let rule = try #require(conflict.repositoryIgnorePattern)
            try await session.pause(until: nil)
            for node in nodes {
                let patterns = try await node.client.ignores("docs").ignore
                try await node.client.setIgnores("docs", patterns + [rule])
                try await node.client.scan("docs")
                #expect(node.file("Docs/\(path)").text == "stash")
                #expect(node.file("Docs/Apps/Project A/main.swift").text == "shared")
                try node.file("Docs/Apps/Project A/main.swift").write(node.name)
                try node.file("Docs/Apps/Project B/\(node.name).swift").write("still syncing")
                try await node.client.scan("docs")
            }
            try await session.resume()
            try await eventually("the neighboring project still syncs") {
                nodes[1].file("Docs/Apps/Project B/mac.swift").exists && nodes[0].file("Docs/Apps/Project B/box.swift").exists
            }
            try await session.wait("sync is complete") { $0.status == .upToDate }
            for node in nodes {
                #expect(node.file("Docs/Apps/Project A/main.swift").text == node.name)
                #expect(node.file("Docs/\(copy)").text == "recoverable")
            }
        }
    }

    @Test func findsAndSettlesConflicts() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let session = try await connectedSession(nodes, directory)
            defer { Task { await session.end() } }
            let trash = directory.appending(path: "trash")
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            await session.useTrash(trash)
            let names = ["one.txt", "two.txt", "three.txt"]
            for name in names { try nodes[0].file("Docs/\(name)").write("original") }
            try await eventually("all files are synced") { names.allSatisfy { nodes[1].file("Docs/\($0)").exists } }
            try await session.wait("all is quiet") { $0.status == .upToDate }

            try await session.pause(until: nil)
            for name in names {
                try nodes[0].file("Docs/\(name)").write("written on the Mac")
                try nodes[1].file("Docs/\(name)").write("written on the server")
            }
            for node in nodes { try await node.client.scan("docs") }
            try await session.resume()
            try await session.wait("the conflicts are listed") { $0.activity.filter { $0.kind == .conflict }.count >= 3 && $0.status == .upToDate }

            let conflicts = try await session.conflicts()
            #expect(Set(conflicts.map(\.path)) == Set(names))
            // Who wrote what is only known from the texts here, and has to match what the app says.
            for conflict in conflicts {
                let isMacs = nodes[0].file("Docs/\(conflict.path)").text == "written on the Mac"
                #expect((conflict.current.device == "box") == !isMacs && (conflict.other.device == "box") == isMacs)
                #expect(conflict.current.device != nil && conflict.other.device != nil && conflict.current.changedAt != nil && conflict.other.changedAt != nil)
            }
            let one = try #require(conflicts.first { $0.path == "one.txt" }), two = try #require(conflicts.first { $0.path == "two.txt" })
            let keptOne = nodes[0].file("Docs/one.txt").text, copyOfTwo = nodes[0].file("Docs/\(two.conflictPath)").text
            #expect(keptOne != nil && copyOfTwo != nil)
            try await session.resolve(one, .keepCurrent)
            try await session.resolve(two, .useConflictCopy)
            let three = try #require(conflicts.first { $0.path == "three.txt" })
            try await session.resolve(three, .keepBoth)
            #expect(nodes[0].file("Docs/one.txt").text == keptOne)
            #expect(nodes[0].file("Docs/two.txt").text == copyOfTwo)
            #expect(try FileManager.default.contentsOfDirectory(atPath: trash.path).sorted() == [one.conflictPath, "two.txt"].sorted())
            try await eventually("the server follows") {
                nodes[1].file("Docs/two.txt").text == copyOfTwo && conflicts.allSatisfy { !nodes[1].file("Docs/\($0.conflictPath)").exists }
                    && Set([nodes[1].file("Docs/three.txt").text, nodes[1].file("Docs/\(three.savedCopyName)").text]) == ["written on the Mac", "written on the server"]
            }
            try await eventually("nothing is left to settle") { try await session.conflicts().isEmpty }
        }
    }

    /// The other server is still there, so the app is connected. But what's missing isn't on that one.
    @Test func waitsForTheServerThatHasTheFiles() async throws {
        try await Lab.run(["mac", "box", "attic"]) { nodes, directory in
            let (mac, attic) = (nodes[0], nodes[2])
            let session = try await connectedSession(nodes, directory)
            defer { Task { await session.end() } }
            try await attic.trust(mac)
            try await session.addServer(ServerDraft(id: attic.id, name: "attic", addresses: [attic.address]))
            try await session.updateFolder(FolderDraft(id: "docs", label: "Docs", path: mac.file("Docs").path, serverIDs: [nodes[1].id, attic.id]))
            try await eventually("both servers have the folder") { attic.file("Docs/.stfolder").exists }
            try await session.wait("all is quiet") { $0.status == .upToDate && $0.servers.allSatisfy(\.isConnected) }

            var options = try #require(await session.wait("the options are known") { $0.options != nil }.options)
            options.limits = SpeedLimits(download: 2000, upload: 0, includeLocalNetwork: true)
            try await session.setEngineOptions(options)
            try Data((0..<30_000_000).map { _ in UInt8.random(in: 0...255) }).write(to: attic.file("Docs/film.mov"))
            try await attic.client.scan("docs")
            try await session.wait("the download has begun") { $0.status == .syncing && $0.transfer.downloadRemaining > 0 && $0.transfer.downloadRemaining < 28_000_000 }
            await attic.stop()

            let waiting = try await session.wait("it has to wait", within: 60) { $0.status == .serverOffline }
            #expect(waiting.headline == "attic is offline")
            #expect(waiting.folders[0].state == .outOfDate && waiting.folders[0].failedItems == 0 && waiting.folders[0].neededItems == 1)
            #expect(waiting.importantProblems.isEmpty)
            #expect(try await session.failedItems(nil).isEmpty)
            #expect(try await session.pendingItems(limit: 10).contains { $0.path == "film.mov" && $0.destination == nil })
            #expect(waiting.server(nodes[1].id)?.pendingItems == 1, "the other server doesn't have it either")
            #expect(!waiting.problems.contains { if case .itemsNotTaken = $0 { true } else { false } })

            options.limits = SpeedLimits()
            try await session.setEngineOptions(options)
            try await attic.start()
            try await session.wait("it goes on", within: 60) { $0.status == .upToDate && $0.servers.allSatisfy(\.isConnected) }
        }
    }

    @Test func aRemovedFolderStaysAwayAndCanComeBack() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let session = try await connectedSession(nodes, directory)
            defer { Task { await session.end() } }
            try nodes[0].file("Docs/a.txt").write("a")
            try await eventually("the server has it") { nodes[1].file("Docs/a.txt").exists }
            try await session.removeFolder("docs")
            #expect(nodes[0].file("Docs/a.txt").exists && nodes[1].file("Docs/a.txt").exists)

            // The server still shares it, and says so whenever it connects.
            try await session.reconnect(nodes[1].id)
            let removed = try await session.wait("it's offered, but quietly") { !$0.dismissedFolders.isEmpty }
            #expect(removed.requests.isEmpty && removed.status == .setUp(.folder))
            #expect(removed.formerFolderPaths == [nodes[0].file("Docs").path])

            try nodes[0].file("Docs/b.txt").write("b")
            try nodes[1].file("Docs/c.txt").write("c")
            try await session.addFolder(FolderDraft(label: "Docs", path: nodes[0].file("Docs").path, serverIDs: [nodes[1].id]))
            try await eventually("both sides have everything") { nodes[1].file("Docs/b.txt").exists && nodes[0].file("Docs/c.txt").exists }
            let back = try await session.wait("all is quiet") { $0.status == .upToDate }
            #expect(back.folders.map(\.id) == ["docs"] && back.dismissedFolders.isEmpty && back.formerFolderPaths.isEmpty)
            #expect(try await nodes[1].client.configuration().folders.count == 1, "no second copy on the server")
            #expect(try await session.conflicts().isEmpty)
        }
    }

    @Test func diagnosticsKeepSecrets() async throws {
        try await Lab.run(["mac", "box"]) { nodes, directory in
            let session = try await connectedSession(nodes, directory)
            defer { Task { await session.end() } }
            let text = await session.diagnostics()
            #expect(text.contains("Status:") && text.contains("Log:"))
            #expect(!text.contains("key-mac"))
            #expect(!text.contains(nodes[0].id.rawValue) && !text.contains(nodes[1].id.rawValue))
            #expect(!text.contains(NSHomeDirectory()))
        }
    }
}
