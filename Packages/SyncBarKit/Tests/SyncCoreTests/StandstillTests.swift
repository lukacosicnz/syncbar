import Foundation
import ServerSetup
import Synchronization
import SyncthingKit
import Testing
@testable import SyncCore

private let start = Date(timeIntervalSince1970: 1_800_000_000)

@Suite struct StandstillDetectorTests {
    private let box = Delivery(folder: "docs", server: Wire.serverID)
    private let photos = Delivery(folder: "photos", server: Wire.serverID)
    private let one = Amount(items: 1, bytes: 34)

    /// Feeds one look per second and returns what is stuck after each.
    private func watch(_ detector: inout StandstillDetector, from first: Int = 0, through last: Int, _ needs: (Int) -> [Delivery: Amount], sent: (Int) -> Int64 = { _ in 0 }) -> [Int: [Delivery: Amount]] {
        Dictionary(uniqueKeysWithValues: (first...last).map { ($0, detector.update(needs($0), sent: [Wire.serverID: sent($0)], at: start + Double($0))) })
    }

    @Test func aFileThatNobodyTakesIsNoticedAfterAMinute() {
        var detector = StandstillDetector()
        let stuck = watch(&detector, through: 65, { _ in [box: one] }, sent: { Int64($0) * 8 })
        #expect(stuck[59] == [:])
        #expect(stuck[60] == [box: one])
        #expect(detector.update([:], sent: [:], at: start + 66) == [:], "it was taken after all")
    }

    @Test func aServerMayTakeLongerBeforeItStartsWithALotOfFiles() {
        var detector = StandstillDetector()
        let many = Amount(items: 9000, bytes: 500_000_000_000)
        let stuck = watch(&detector, through: 180, { _ in [box: many] })
        #expect(stuck[179] == [:] && stuck[180] == [box: many])
    }

    @Test func aClockThatIsSetBackStartsOver() {
        var detector = StandstillDetector()
        _ = watch(&detector, through: 30, { _ in [box: one] })
        #expect(watch(&detector, from: -3600, through: -3540, { _ in [box: one] })[-3540] == [box: one], "instead of after an hour")
    }

    /// What is needed and what is stuck can be from different moments.
    @Test func neverMoreDeletionsThanItems() {
        #expect(Amount(items: 10, deletions: 5) - Amount(items: 8, deletions: 2) == Amount(items: 2, deletions: 2))
        #expect(Amount(items: 3, deletions: 3) - Amount(items: 8) == Amount())
    }

    @Test func slowIsNotStuck() {
        var detector = StandstillDetector()
        let film = Amount(items: 1, bytes: 9_000_000_000)
        let stuck = watch(&detector, through: 600, { _ in [box: film] }, sent: { Int64($0) * 2000 })
        #expect(stuck.values.allSatisfy { $0.isEmpty })
    }

    @Test func somethingElseOnItsWayChangesNothing() {
        var detector = StandstillDetector()
        // The second folder is uploaded from 70 to 90, with the last data right before the server reports it done.
        let stuck = watch(&detector, through: 200, { (70..<90).contains($0) ? [box: one, photos: Amount(items: 5, bytes: 40_000_000)] : [box: one] }, sent: { Int64(min(max($0, 70), 90) - 70) * 2_000_000 })
        #expect((60...200).filter { stuck[$0] != [box: one] } == [])
    }

    @Test func aStuckFileIsFoundAmongOthersThatArrive() {
        var detector = StandstillDetector()
        // One file is always left, and every few seconds a small one comes and goes.
        let stuck = watch(&detector, through: 100, { [box: $0 % 10 < 3 ? Amount(items: 2, bytes: 1034) : one] }, sent: { Int64($0 / 10) * 1100 })
        #expect(stuck[100] == [box: one])
    }

    /// It has the parts of a big file already, under other names, and only has to put them together.
    @Test func aServerThatCopiesByItselfIsNotStuck() {
        var detector = StandstillDetector()
        let results = watch(&detector, through: 600, { [box: Amount(items: 1, bytes: Int64(50_000_000_000 - $0 * 50_000_000))] })
        #expect(results.values.allSatisfy { $0.isEmpty })
    }

    @Test func goesOnWhenTheServerDoes() {
        var detector = StandstillDetector()
        let film = Amount(items: 1, bytes: 900_000_000)
        _ = watch(&detector, through: 200, { _ in [box: film] })
        // It was busy with its own files. Until the film is complete, nothing but the traffic tells.
        let later = watch(&detector, from: 201, through: 210, { _ in [box: film] }, sent: { Int64($0 - 200) * 9_000_000 })
        #expect(later.values.allSatisfy { $0.isEmpty })
    }

    @Test func sleepAndDroppedConnectionsStartOver() {
        var detector = StandstillDetector()
        _ = watch(&detector, through: 50, { _ in [box: one] })
        #expect(detector.update([box: one], sent: [:], at: start + 3000) == [:])
        _ = watch(&detector, from: 3001, through: 3050, { _ in [box: one] })
        _ = detector.update([:], sent: [:], at: start + 3051)
        let again = watch(&detector, from: 3052, through: 3100, { _ in [box: one] })
        #expect(again.values.allSatisfy { $0.isEmpty })
    }
}

@Suite struct StuckItemsTests {
    private static let caseConflict = #"syncing: finishing: checking existing file: remote "Readme.txt" uses different upper or lowercase characters than local "README.txt"; change the casing on either side to match the other"#

    @Test func whatCannotBeWrittenIsNotWork() throws {
        var state = try Wire.healthy(folder: #"{"state":"idle","globalBytes":1000,"needBytes":2,"needFiles":1,"errors":1}"#)
        state.fileErrors["docs"] = [FileError(path: "Readme.txt", error: Self.caseConflict)]
        state.noteLeftovers()
        #expect(state.workload() == Workload())
        var snapshot = state.makeSnapshot(Wire.context())
        #expect(snapshot.status == .attention(count: 1))
        #expect(snapshot.folders[0].state == .upToDate && snapshot.folders[0].neededItems == 0 && snapshot.folders[0].failedItems == 1)

        // Every few minutes Syncthing tries again, and has no errors while it does.
        state.folders["docs"]?.state = "syncing"
        state.folders["docs"]?.errors = 0
        state.noteLeftovers()
        #expect(state.workload() == Workload())
        #expect(state.makeSnapshot(Wire.context()).folders[0].state == .upToDate)

        // A new file is something else.
        state.folders["docs"]?.needFiles = 2
        state.folders["docs"]?.needBytes = 5_000_002
        state.noteLeftovers()
        #expect(state.workload().download == 5_000_000 && state.workload().items == 1)
        snapshot = state.makeSnapshot(Wire.context())
        #expect(snapshot.folders[0].state == .syncing && snapshot.folders[0].neededItems == 1)
    }

    /// The other server has got a new file, but went away before this Mac could get it.
    @Test func filesOnAServerThatIsAwayHaveNotFailed() throws {
        var state = try Wire.healthy(folder: #"{"state":"idle","globalBytes":1000,"needBytes":400,"needFiles":1,"errors":1}"#)
        state.fileErrors["docs"] = [FileError(path: "b.txt", error: "no connected device has the required version of this file")]
        state.noteLeftovers()
        #expect(state.makeSnapshot(Wire.context()).status == .attention(count: 1), "everyone is here, and nobody has it")

        let attic = DeviceID(trusted: "P56IOI7-MZJNU2Y-IQGDREY-DM2MGTI-MGL3BXN-PQ6W5BM-TBBZ4TJ-XZWICQ2")
        var device = try #require(state.configuration?.devices.first { $0.deviceID == Wire.serverID })
        device.deviceID = attic
        device.name = "attic"
        state.configuration?.devices.append(device)
        state.configuration?.folders[0].devices.append(FolderConfiguration.Member(deviceID: attic))
        let snapshot = state.makeSnapshot(Wire.context())
        #expect(snapshot.status == .serverOffline)
        #expect(snapshot.headline == "attic is offline")
        #expect(snapshot.detail().hasSuffix("400\u{A0}bytes\u{A0}waiting"))
        #expect(snapshot.folders[0].state == .outOfDate && snapshot.folders[0].failedItems == 0 && snapshot.folders[0].neededItems == 1)
        #expect(state.workload().items == 0)
    }

    /// The server went away in the middle of a big download, Syncthing gave up on the rest, and now the server is back.
    @Test func aDownloadThatGoesOnIsShown() throws {
        func event(_ type: String, _ data: String) throws -> SyncthingEvent { try Wire.decode("{\"id\":1,\"time\":\"2026-12-25T07:02:36Z\",\"type\":\"\(type)\",\"data\":\(data)}") }
        func summary(_ state: String, errors: Int, gigabytes: Int) throws -> SyncthingEvent {
            try event("FolderSummary", "{\"folder\":\"docs\",\"summary\":{\"state\":\"\(state)\",\"errors\":\(errors),\"globalBytes\":50000000000,\"globalFiles\":300,\"needBytes\":\(gigabytes)000000000,\"needFiles\":\(gigabytes * 5)}}")
        }
        var state = try Wire.healthy(connected: false)
        _ = state.apply(try event("FolderErrors", #"{"folder":"docs","errors":[{"path":"a","error":"no connected device has the required version of this file"}]}"#))
        _ = state.apply(try summary("idle", errors: 1, gigabytes: 40))
        state.noteConnections(at: Wire.now)
        state.noteLeftovers()
        #expect(state.makeSnapshot(Wire.context()).status == .serverOffline)

        state.connections[Wire.server] = try Wire.connection(true, since: Wire.now - 1)
        for (name, errors, gigabytes) in [("idle", 1, 40), ("sync-waiting", 1, 40), ("sync-preparing", 0, 40), ("syncing", 0, 39), ("syncing", 0, 1)] {
            _ = state.apply(try event("StateChanged", "{\"folder\":\"docs\",\"from\":\"\",\"to\":\"\(name)\"}"))
            _ = state.apply(try summary(name, errors: errors, gigabytes: gigabytes))
            state.noteConnections(at: Wire.now)
            state.noteLeftovers()
            #expect(state.makeSnapshot(Wire.context()).status == .syncing, "\(name), \(gigabytes) GB")
            #expect(state.workload().download == Int64(gigabytes) * 1_000_000_000)
        }
    }

    @Test func whatAServerLeavesIsAProblemAndNotWork() throws {
        var state = try Wire.healthy(completion: #"{"completion":99,"globalBytes":1000,"needBytes":34,"needItems":1,"needDeletes":1,"remoteState":"valid"}"#)
        let delivery = Delivery(folder: "docs", server: Wire.serverID)
        #expect(state.deliveries() == [delivery: Amount(items: 2, deletions: 1, bytes: 34)])
        #expect(state.workload().items == 2)
        state.stuck = state.deliveries()
        #expect(state.workload() == Workload())

        var snapshot = state.makeSnapshot(Wire.context())
        #expect(snapshot.status == .attention(count: 1))
        #expect(snapshot.problems == [.itemsNotTaken(folderID: "docs", name: "Docs", serverID: Wire.serverID, serverName: "box", count: 2, isEncrypted: false)])
        #expect(snapshot.servers[0].pendingItems == 2 && snapshot.folders[0].outgoingItems == 0)

        // An encrypted copy of something that was deleted does no harm.
        let index = try #require(state.configuration?.folders[0].devices.firstIndex { $0.deviceID == Wire.serverID })
        state.configuration?.folders[0].devices[index].encryptionPassword = "secret"
        snapshot = state.makeSnapshot(Wire.context())
        #expect(snapshot.problems == [.itemsNotTaken(folderID: "docs", name: "Docs", serverID: Wire.serverID, serverName: "box", count: 1, isEncrypted: true)])
        state.stuck = [delivery: Amount(items: 1, deletions: 1)]
        #expect(state.makeSnapshot(Wire.context()).problems == [])
    }

    @Test func aBusyServerIsScanningNotAProblem() throws {
        var state = try Wire.healthy(completion: #"{"completion":99,"globalBytes":1000,"needBytes":340,"needItems":23,"needDeletes":0,"remoteState":"valid"}"#)
        let delivery = Delivery(folder: "docs", server: Wire.serverID)
        state.stuck = state.deliveries()
        state.remoteHolds[delivery] = .busy(.scanning)

        let snapshot = state.makeSnapshot(Wire.context())
        #expect(snapshot.importantProblems.isEmpty)
        #expect(snapshot.status == .scanning)
        #expect(snapshot.detail() == "box is checking “Docs”")
        #expect(snapshot.problems == [.itemsNotTaken(folderID: "docs", name: "Docs", serverID: Wire.serverID, serverName: "box", count: 23, isEncrypted: false, hold: .busy(.scanning))])
        #expect(snapshot.problems[0].severity == .info)
        #expect(snapshot.problems[0].title == "box is checking “Docs”")
        #expect(snapshot.problems[0].message.contains("23 items are waiting while box checks its files"))

        // Notifications stay quiet while the server is simply scanning.
        var planner = AnnouncementPlanner()
        #expect(planner.update(snapshot, settings: AppSettings.Notifications(), isWatching: false, now: start).show.isEmpty)
        #expect(planner.update(snapshot, settings: AppSettings.Notifications(), isWatching: false, now: start + 120).show.isEmpty)
    }

    @Test func aRemoteFailureExplainsItselfAndFallbackMentionsScanning() throws {
        var state = try Wire.healthy(completion: #"{"completion":99,"globalBytes":1000,"needBytes":340,"needItems":3,"needDeletes":0,"remoteState":"valid"}"#)
        let delivery = Delivery(folder: "docs", server: Wire.serverID)
        state.stuck = state.deliveries()

        let fallback = state.makeSnapshot(Wire.context())
        #expect(fallback.status == .attention(count: 1))
        #expect(fallback.importantProblems[0].message.contains("checking its files"))

        state.remoteHolds[delivery] = .failed(reasons: ["Not enough free disk space."], causes: [.diskFull])
        let full = state.makeSnapshot(Wire.context())
        #expect(full.status == .attention(count: 1))
        #expect(full.importantProblems[0].message == "On box: Not enough free disk space. Syncing continues by itself when there’s space again.")

        state.remoteHolds[delivery] = .failed(reasons: ["Permission denied."], causes: [.noPermission])
        let denied = state.makeSnapshot(Wire.context())
        #expect(denied.importantProblems[0].message == "On box: Permission denied. The user that runs Syncthing there may not write to this folder.")
    }

    @Test func checkingTheServerOverSSHDoesNotFlashAWarning() throws {
        var state = try Wire.healthy(completion: #"{"completion":99,"globalBytes":1000,"needBytes":340,"needItems":3,"needDeletes":0,"remoteState":"valid"}"#)
        let delivery = Delivery(folder: "docs", server: Wire.serverID)
        state.stuck = state.deliveries()
        state.checkingStuck = [delivery]

        let snapshot = state.makeSnapshot(Wire.context())
        #expect(snapshot.problems.isEmpty)
        #expect(snapshot.status == .scanning)
        #expect(snapshot.detail() == "Waiting for box")
    }
}

@Suite struct RemoteStandstillTests {
    private func makeSession(local: FakeDaemon, remote: FakeDaemon? = nil, onProbe: (@Sendable (SSHTarget) -> Void)? = nil) async throws -> (SyncSession, Watcher) {
        let provisioner = FakeProvisioner(daemons: remote.map { ["box": $0] } ?? [:], onWithDaemon: onProbe)
        let session = SyncSession(host: FakeHost(daemon: local), provisioner: provisioner, memoryFile: nil, watchesSystem: false)
        await session.setAttentive(true)
        await session.configureStuckTiming(patience: 0.2, recheck: 0.3, backoff: 600)
        let watcher = Watcher()
        await watcher.follow(session)
        try await waitUntil("the session runs") { await session.phase == .running }
        await session.remember(SSHTarget(destination: "box"), for: FakeDaemon.a)
        return (session, watcher)
    }

    @Test func aServerThatIsScanningDoesNotWarnAndUpdatesWhenItFails() async throws {
        let local = try await FakeDaemon("box")
        local.edit { $0.completion[FakeDaemon.a] = ["completion": 99, "globalBytes": 1000, "needBytes": 340, "needItems": 3, "needDeletes": 0, "remoteState": "valid"] }
        let remote = try await FakeDaemon()
        remote.edit {
            $0.myID = FakeDaemon.a.rawValue
            $0.status = ["state": "scanning", "globalBytes": 1000, "globalFiles": 10, "errors": 0]
        }

        let (session, watcher) = try await makeSession(local: local, remote: remote)
        defer { Task { await session.end() } }

        try await waitUntil("remote scanning is detected") {
            let s = await session.makeSnapshot()
            return s.problems == [.itemsNotTaken(folderID: "docs", name: "Docs", serverID: FakeDaemon.a, serverName: "box", count: 3, isEncrypted: false, hold: .busy(.scanning))]
        }
        let scanning = await session.makeSnapshot()
        #expect(scanning.importantProblems.isEmpty)
        #expect(scanning.status == .scanning)
        #expect(scanning.detail() == "box is checking “Docs”")
        // Never flashed a disk-full warning while the first SSH check was in flight.
        #expect(await watcher.seen.allSatisfy { $0.importantProblems.isEmpty })

        // Now the remote folder actually hits a disk-full error.
        remote.edit { $0.status = ["state": "error", "error": "insufficient space on disk", "globalBytes": 1000, "globalFiles": 10, "errors": 0] }
        try await waitUntil("remote disk error surfaces") {
            let s = await session.makeSnapshot()
            return s.importantProblems == [.itemsNotTaken(folderID: "docs", name: "Docs", serverID: FakeDaemon.a, serverName: "box", count: 3, isEncrypted: false,
                                                          hold: .failed(reasons: ["Not enough free disk space."], causes: [.diskFull]))]
        }
        let failed = await session.makeSnapshot()
        #expect(failed.status == .attention(count: 1))
        #expect(failed.importantProblems[0].message == "On box: Not enough free disk space. Syncing continues by itself when there’s space again.")

        // Once the server pulls the items, everything clears immediately.
        local.edit {
            $0.completion[FakeDaemon.a] = ["completion": 100, "globalBytes": 1000, "needBytes": 0, "needItems": 0, "needDeletes": 0, "remoteState": "valid"]
            $0.emit("FolderCompletion", ["folder": "docs", "device": FakeDaemon.a.rawValue, "completion": 100, "globalBytes": 1000, "needBytes": 0, "needItems": 0, "needDeletes": 0, "remoteState": "valid"])
        }
        try await waitUntil("standstill clears") {
            let s = await session.makeSnapshot()
            return s.problems.isEmpty && s.status == .upToDate
        }
    }

    @Test func aRemoteFileErrorIsShownDirectly() async throws {
        let local = try await FakeDaemon("box")
        local.edit { $0.completion[FakeDaemon.a] = ["completion": 99, "globalBytes": 1000, "needBytes": 340, "needItems": 2, "needDeletes": 0, "remoteState": "valid"] }
        let remote = try await FakeDaemon()
        remote.edit {
            $0.myID = FakeDaemon.a.rawValue
            $0.status = ["state": "idle", "globalBytes": 1000, "globalFiles": 10, "errors": 1]
            $0.folderErrors = [["path": "a.txt", "error": "syncing: open a.txt: permission denied"]]
        }

        let (session, _) = try await makeSession(local: local, remote: remote)
        defer { Task { await session.end() } }

        try await waitUntil("remote file error surfaces") {
            let s = await session.makeSnapshot()
            return s.importantProblems == [.itemsNotTaken(folderID: "docs", name: "Docs", serverID: FakeDaemon.a, serverName: "box", count: 2, isEncrypted: false,
                                                          hold: .failed(reasons: ["Permission denied."], causes: [.noPermission]))]
        }
        #expect(await session.makeSnapshot().importantProblems[0].message == "On box: Permission denied. The user that runs Syncthing there may not write to this folder.")
    }

    @Test func anUnreachableSSHProbeFallsBackAndBacksOff() async throws {
        let local = try await FakeDaemon("box")
        local.edit { $0.completion[FakeDaemon.a] = ["completion": 99, "globalBytes": 1000, "needBytes": 340, "needItems": 2, "needDeletes": 0, "remoteState": "valid"] }
        let attempts = Mutex(0)

        let (session, _) = try await makeSession(local: local, remote: nil) { _ in attempts.withLock { $0 += 1 } }
        defer { Task { await session.end() } }

        try await waitUntil("fallback warning appears") {
            let s = await session.makeSnapshot()
            return s.importantProblems == [.itemsNotTaken(folderID: "docs", name: "Docs", serverID: FakeDaemon.a, serverName: "box", count: 2, isEncrypted: false, hold: .unknown)]
        }
        // Multiple sampler ticks later, SSH isn't retried during backoff.
        try await Task.sleep(for: .milliseconds(1200))
        #expect(attempts.withLock { $0 } == 1)
    }
}

private extension SyncSession {
    func configureStuckTiming(patience: TimeInterval, recheck: TimeInterval, backoff: TimeInterval) {
        standstills.shortPatience = patience
        standstills.patience = patience
        stuckRecheckInterval = recheck
        stuckFailureBackoff = backoff
    }
}

@Suite struct FolderFilesTests {
    @Test func touchingMovesTheDateByAThousandthOfASecondAndNothingElse() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "SyncBarTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root.appending(path: "sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "sub/ünï code.txt"), link = root.appending(path: "link")
        try Data("text".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        func date() -> timespec {
            var info = stat()
            _ = lstat(file.path(percentEncoded: false), &info)
            return info.st_mtimespec
        }
        // The last nanosecond of a second.
        #expect(utimensat(AT_FDCWD, file.path(percentEncoded: false), [timespec(tv_sec: 1_700_000_000, tv_nsec: 0), timespec(tv_sec: 1_700_000_000, tv_nsec: 999_999_999)], 0) == 0)
        #expect(FolderFiles(root: root).touch("sub/ünï code.txt"))
        #expect(date().tv_sec == 1_700_000_001 && date().tv_nsec == 999_999)
        #expect(try String(contentsOf: file, encoding: .utf8) == "text")

        for path in ["sub", "link", "missing.txt", "../outside", ""] { #expect(!FolderFiles(root: root).touch(path)) }
        #expect(date().tv_nsec == 999_999, "a link isn't followed")
    }
}
