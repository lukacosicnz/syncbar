import Foundation
import IOKit.pwr_mgt
import SyncthingKit
import Testing
@testable import SyncCore

/// How the session deals with a Syncthing that is slow, refuses something, or is changed by somebody else meanwhile.
@Suite struct SessionPolicyTests {
    private let onBattery = { var conditions = SystemConditions(); conditions.isOnBattery = true; return conditions }()
    private let pausesOnBattery = { var settings = AppSettings(); settings.pausesOnBattery = true; return settings }()

    private func start(_ daemon: FakeDaemon, _ settings: AppSettings = AppSettings(), memory: URL? = nil,
                       onRestart: @escaping @Sendable (FakeDaemon) async throws -> Void = { $0.restart() }) async throws -> (SyncSession, Watcher) {
        let session = SyncSession(host: FakeHost(daemon: daemon, onRestart: onRestart), provisioner: FakeProvisioner(), memoryFile: memory, watchesSystem: false)
        await session.apply(settings)
        let watcher = Watcher()
        await watcher.follow(session)
        try await waitUntil("the session runs") { await session.phase == .running }
        return (session, watcher)
    }

    // MARK: Pauses

    @Test func resumingOneServerDoesNotLeaveTheOthersPausedForGood() async throws {
        let daemon = try await FakeDaemon("box", "attic")
        let (session, _) = try await start(daemon)
        defer { Task { await session.end() } }
        try await session.pause(until: .now + 3)
        #expect(await session.makeSnapshot().status == .paused(PauseState(reason: .user, until: await session.memory.pause?.until)))
        try await session.setServer(FakeDaemon.a, paused: false)
        #expect(await session.makeSnapshot().status == .upToDate, "one of them is syncing")
        await session.applyPolicies()
        #expect(daemon.isPaused(FakeDaemon.b))
        try await waitUntil("the pause is over") {
            await session.applyPolicies()
            return !daemon.isPaused(FakeDaemon.b)
        }
    }

    /// Syncthing announces that the first one is paused, and what was asked for because of that arrives last.
    @Test func anOldAnswerDoesNotReplaceANewerOne() async throws {
        let daemon = try await FakeDaemon("box", "attic")
        let (session, watcher) = try await start(daemon)
        defer { Task { await session.end() } }
        try await waitUntil("everything is fine") { await watcher.headlines.last == "Up to date" }
        daemon.edit {
            $0.delays["POST /rest/system/pause"] = 0.15
            $0.travels["GET /rest/config"] = [0.6]
        }
        await watcher.clear()
        try await session.pause(until: nil)
        #expect(await session.makeSnapshot().status == .paused(PauseState(reason: .user)))
        #expect(daemon.edit { $0.travels["GET /rest/config"]?.isEmpty } == true, "the other one is on its way")
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(25))
            #expect(await session.makeSnapshot().status == .paused(PauseState(reason: .user)))
        }
        #expect(await watcher.headlines == ["Paused"])
    }

    @Test func aRuleThatEndsResumesWhatItPaused() async throws {
        let daemon = try await FakeDaemon("box", "attic")
        let (session, _) = try await start(daemon, pausesOnBattery)
        defer { Task { await session.end() } }
        await session.handle(.conditions(onBattery))
        #expect(daemon.isPaused(FakeDaemon.a) && daemon.isPaused(FakeDaemon.b))
        try await session.setServer(FakeDaemon.a, paused: false)
        await session.applyPolicies()
        #expect(!daemon.isPaused(FakeDaemon.a) && daemon.isPaused(FakeDaemon.b), "the user has a say in that")
        await session.handle(.conditions(SystemConditions()))
        #expect(!daemon.isPaused(FakeDaemon.b))
    }

    @Test func aPauseThatFailsHalfwayIsFinishedAndUndone() async throws {
        let daemon = try await FakeDaemon("box", "attic")
        daemon.edit { $0.failures["POST /rest/system/pause attic"] = 1 }
        let (session, _) = try await start(daemon, pausesOnBattery)
        defer { Task { await session.end() } }
        await session.handle(.conditions(onBattery))
        #expect(daemon.isPaused(FakeDaemon.a) && !daemon.isPaused(FakeDaemon.b))
        await session.applyPolicies()
        #expect(daemon.isPaused(FakeDaemon.b), "tried again")
        await session.handle(.conditions(SystemConditions()))
        #expect(!daemon.isPaused(FakeDaemon.a) && !daemon.isPaused(FakeDaemon.b))
    }

    @Test func aPauseThatWasCutOffIsUndoneAtTheNextLaunch() async throws {
        let daemon = try await FakeDaemon("box", "attic")
        daemon.edit { $0.devices[0].paused = true }
        var memory = SessionMemory()
        memory.pause = PauseRecord(reason: .battery, until: nil, devices: [FakeDaemon.a, FakeDaemon.b])
        let file = daemon.home.appending(path: "session.json")
        SessionStore(file: file).save(memory)
        let (session, _) = try await start(daemon, memory: file)
        defer { Task { await session.end() } }
        try await waitUntil("it's resumed") { !daemon.isPaused(FakeDaemon.a) }
    }

    @Test func connectingAgainDoesNotUndoAPauseNorLookLikeOne() async throws {
        let daemon = try await FakeDaemon("box", "attic")
        let (session, watcher) = try await start(daemon)
        defer { Task { await session.end() } }
        try await waitUntil("everything is fine") { await watcher.headlines.last == "Up to date" }
        await watcher.clear()
        daemon.edit { $0.delays = ["POST /rest/system/pause": 0.05, "POST /rest/system/resume": 0.3] }
        try await session.reconnect(FakeDaemon.a)
        #expect(await !watcher.headlines.contains("Paused"))
        #expect(!daemon.isPaused(FakeDaemon.a))

        async let reconnected: Void = session.reconnect(FakeDaemon.a)
        try await Task.sleep(for: .milliseconds(150))
        try await session.pause(until: nil)
        try await reconnected
        await session.applyPolicies()
        #expect(daemon.isPaused(FakeDaemon.a) && daemon.isPaused(FakeDaemon.b))
        #expect(await session.memory.pause?.devices.count == 2)
        try await session.resume()
        #expect(!daemon.isPaused(FakeDaemon.a) && !daemon.isPaused(FakeDaemon.b))
    }

    /// They were paused one by one, so the end of a rule has nothing to do with them.
    @Test func aRuleLeavesServersAloneThatWerePausedBefore() async throws {
        let daemon = try await FakeDaemon("box", "attic")
        daemon.edit { for index in $0.devices.indices { $0.devices[index].paused = true } }
        let (session, _) = try await start(daemon, pausesOnBattery)
        defer { Task { await session.end() } }
        await session.handle(.conditions(onBattery))
        #expect(await session.makeSnapshot().status == .paused(PauseState(reason: .user)), "connecting power won't change anything")
        await session.handle(.conditions(SystemConditions()))
        #expect(daemon.isPaused(FakeDaemon.a) && daemon.isPaused(FakeDaemon.b))
        await session.handle(.conditions(onBattery))
        await session.prepareToQuit()
        #expect(daemon.isPaused(FakeDaemon.a) && daemon.isPaused(FakeDaemon.b))
        try await session.resume()
        #expect(!daemon.isPaused(FakeDaemon.a) && !daemon.isPaused(FakeDaemon.b), "but the button means all of them")
    }

    @Test func resumingDuringAPauseThatIsStillUnderWayEndsIt() async throws {
        let daemon = try await FakeDaemon("box", "attic")
        let (session, _) = try await start(daemon, pausesOnBattery)
        defer { Task { await session.end() } }
        daemon.edit { $0.delays["POST /rest/system/pause"] = 0.3 }
        async let paused: Void = session.handle(.conditions(onBattery))
        try await Task.sleep(for: .milliseconds(150))
        try await session.resume()
        await paused
        #expect(!daemon.isPaused(FakeDaemon.a) && !daemon.isPaused(FakeDaemon.b), "nobody would resume them later")
    }

    @Test func aPauseThatIsOverMakesWayForARule() async throws {
        let daemon = try await FakeDaemon("box")
        let (session, _) = try await start(daemon, pausesOnBattery)
        defer { Task { await session.end() } }
        try await session.pause(until: .now + 0.5)
        await session.handle(.conditions(onBattery))
        try await waitUntil("the rule is in charge") {
            await session.applyPolicies()
            return await session.memory.pause?.reason == .battery
        }
        #expect(daemon.edit { $0.requests.count { $0.hasPrefix("POST /rest/system/resume") } } == 0)
        await session.handle(.conditions(SystemConditions()))
        #expect(!daemon.isPaused(FakeDaemon.a))
    }

    /// The app quits after a few seconds in any case. Until then, it shouldn't keep the processor busy.
    @Test func quittingDoesNotWaitForADaemonThatHangs() async throws {
        let daemon = try await FakeDaemon("box")
        let (session, _) = try await start(daemon, pausesOnBattery)
        defer { Task { await session.end() } }
        daemon.edit { $0.delays["POST /rest/system/pause"] = 4 }
        let paused = Task { await session.handle(.conditions(onBattery)) }
        try await Task.sleep(for: .milliseconds(200))
        let farewell = Task { await session.prepareToQuit() }
        try await Task.sleep(for: .milliseconds(200))
        let start = Date.now
        farewell.cancel()
        await farewell.value
        #expect(Date.now.timeIntervalSince(start) < 1)
        await paused.value
    }

    @Test func nothingIsPausedOnTheWayOut() async throws {
        let daemon = try await FakeDaemon("box")
        let (session, _) = try await start(daemon, pausesOnBattery)
        defer { Task { await session.end() } }
        await session.handle(.conditions(onBattery))
        #expect(daemon.isPaused(FakeDaemon.a))
        await session.prepareToQuit()
        await session.applyPolicies()
        #expect(!daemon.isPaused(FakeDaemon.a))
    }

    // MARK: Slow mode

    @Test func switchingSlowModeOnAndOffQuicklyKeepsTheLimits() async throws {
        let daemon = try await FakeDaemon("box")
        daemon.edit { $0.delays["PATCH /rest/config/options"] = 0.3 }
        let (session, _) = try await start(daemon)
        defer { Task { await session.end() } }
        var slow = AppSettings()
        slow.slowMode.isOn = true
        async let first: Void = session.apply(slow)
        try await Task.sleep(for: .milliseconds(100))
        await session.apply(AppSettings())
        await first
        await session.applyPolicies()
        #expect(daemon.edit { $0.options["maxRecvKbps"] as? Int } == 0)
        #expect(await session.memory.limitsBeforeSlowMode == nil)
    }

    @Test func slowModeDoesNotLiftTheLimitAtHome() async throws {
        let daemon = try await FakeDaemon("box")
        var slow = AppSettings()
        slow.slowMode.isOn = true
        let (session, _) = try await start(daemon, slow)
        defer { Task { await session.end() } }
        let limit = slow.slowMode.limits.download
        try await waitUntil("slow mode is on") { daemon.edit { $0.options["maxRecvKbps"] as? Int } == limit }
        #expect(daemon.edit { $0.options["limitBandwidthInLan"] as? Bool } == true)
    }

    // MARK: Staying awake

    /// Whether this process keeps the Mac from sleeping, as `pmset -g assertions` would say.
    private var isKeepingMacAwake: Bool {
        var list: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&list) == kIOReturnSuccess, let all = list?.takeRetainedValue() as? [Int32: [[String: Any]]] else { return false }
        return all[getpid()]?.contains { $0[kIOPMAssertionNameKey] as? String == "Files are syncing" } ?? false
    }

    /// Nothing that is shown changes at that moment.
    @Test func theMacMaySleepAsSoonAsItRunsOnBattery() async throws {
        let daemon = try await FakeDaemon("box")
        daemon.edit {
            $0.status = ["state": "syncing", "globalBytes": 1_000_000, "globalFiles": 50, "needBytes": 500_000, "needFiles": 20, "errors": 0]
            $0.need = (0..<20).map { ["name": "new\($0)", "size": 25_000] }
        }
        var settings = AppSettings()
        settings.keepsMacAwake = true
        let (session, watcher) = try await start(daemon, settings)
        defer { Task { await session.end() } }
        try await waitUntil("it's syncing") { await watcher.seen.last?.status == .syncing }
        #expect(isKeepingMacAwake)
        await session.handle(.conditions(onBattery))
        #expect(!isKeepingMacAwake)
        await session.handle(.conditions(SystemConditions()))
        #expect(isKeepingMacAwake)
        await session.apply(AppSettings())
        #expect(!isKeepingMacAwake)
    }

    // MARK: The daemon

    /// Status calls are the expensive part for Syncthing.
    @Test func readsEverythingOnlyOnceAtTheStart() async throws {
        let daemon = try await FakeDaemon("box")
        daemon.emit("LocalChangeDetected", ["folder": "docs", "path": "before.txt", "action": "modified", "type": "file"])
        let (session, _) = try await start(daemon)
        defer { Task { await session.end() } }
        try await Task.sleep(for: .seconds(1))
        #expect(daemon.edit { $0.requests.count { $0 == "GET /rest/db/status" } } == 1)
        #expect(await session.makeSnapshot().activity.map(\.path) == ["before.txt"])
        daemon.emit("LocalChangeDetected", ["folder": "docs", "path": "after.txt", "action": "modified", "type": "file"])
        try await waitUntil("what happens next is noticed", within: 5) { await session.makeSnapshot().activity.map(\.path) == ["after.txt", "before.txt"] }
    }

    /// Syncthing only answers when a scan is done, and that can take an hour.
    @Test func aLongScanDoesNotKeepAnybodyWaiting() async throws {
        let daemon = try await FakeDaemon("box")
        let (session, _) = try await start(daemon)
        defer { Task { await session.end() } }
        daemon.edit { $0.delays["POST /rest/db/scan"] = 8 }
        let start = Date.now
        try await session.rescan(folderID: "docs")
        #expect((1.5...4).contains(Date.now.timeIntervalSince(start)))
    }

    @Test func anUpdateThatIsAlreadyThereDoesNotStartAnything() async throws {
        let daemon = try await FakeDaemon("box")
        daemon.edit { $0.quiet = 1 }
        let (session, _) = try await start(daemon)
        defer { Task { await session.end() } }
        daemon.edit { $0.latest = "v2.2.1" }
        try await session.checkForEngineUpdate()
        #expect(await session.makeSnapshot().engine.update == .available(version: "v2.2.1"))
        // Nobody has noticed yet.
        daemon.edit { $0.version = "v2.2.1" }
        try await session.installEngineUpdate()
        #expect(await session.makeSnapshot().engine.phase == .running)

        daemon.edit { $0.latest = "v2.2.2" }
        try await session.checkForEngineUpdate()
        daemon.restart(version: "v2.2.2")
        try await waitUntil("the new version is seen") { await session.makeSnapshot().engine.version == "v2.2.2" }
        if case .available = await session.makeSnapshot().engine.update { Issue.record("it's running already") }
    }

    @Test func aRestartThatIsRefusedChangesNothing() async throws {
        let daemon = try await FakeDaemon("box")
        let (session, _) = try await start(daemon) { _ in throw ActionError("The program is missing.") }
        defer { Task { await session.end() } }
        await #expect(throws: ActionError.self) { try await session.restartEngine() }
        #expect(await session.makeSnapshot().engine.phase == .running)
    }

    @Test func aRestartThatNeverHappensIsForgotten() async throws {
        let daemon = try await FakeDaemon("box")
        daemon.edit { $0.quiet = 0.3 }
        let (session, _) = try await start(daemon)
        defer { Task { await session.end() } }
        await session.expect(.starting, for: 1)
        #expect(await session.makeSnapshot().engine.phase == .starting)
        try await waitUntil("it's still there", within: 5) { await session.makeSnapshot().engine.phase == .running }
    }

    @Test func switchesToAnotherSyncthingAtOnce() async throws {
        let old = try await FakeDaemon("box", "attic"), new = try await FakeDaemon("cellar")
        let (session, _) = try await start(old)
        defer { Task { await session.end() } }
        let noise = Task { while !Task.isCancelled { old.summarize(); try? await Task.sleep(for: .milliseconds(300)) } }
        var settings = AppSettings()
        settings.ownEngine = .init(address: "http://127.0.0.1:\(new.port)", apiKey: "key")
        await session.apply(settings)
        try await waitUntil("the new one is there", within: 5) {
            let snapshot = await session.makeSnapshot()
            return snapshot.engine.phase == .running && snapshot.servers.map(\.name) == ["cellar"]
        }
        noise.cancel()
    }

    /// Something that was asked of the old one is only done when the new one is there.
    @Test func anActionForTheOldSyncthingIsNotMistakenForTheNewOne() async throws {
        let old = try await FakeDaemon("box", "attic"), new = try await FakeDaemon("cellar")
        let (session, _) = try await start(old)
        defer { Task { await session.end() } }
        old.edit { $0.delays["PATCH /rest/config/options"] = 1.5 }
        async let late: Void = session.setLimits(SpeedLimits(download: 5))
        try await Task.sleep(for: .milliseconds(200))
        var settings = AppSettings()
        settings.ownEngine = .init(address: "http://127.0.0.1:\(new.port)", apiKey: "key")
        await session.apply(settings)
        try await waitUntil("the new one is there", within: 5) { await session.makeSnapshot().servers.map(\.name) == ["cellar"] }
        try? await late
        #expect(await session.makeSnapshot().servers.map(\.name) == ["cellar"])
    }

    // MARK: Folders

    private func offer(_ folder: String, from server: DeviceID, encrypted: Bool = false) -> IncomingRequest {
        .folder(id: folder, label: "Pictures", from: server, serverName: "", isEncrypted: encrypted)
    }

    @Test func aFolderThatTwoServersOfferIsSharedWithBoth() async throws {
        let daemon = try await FakeDaemon("box", "attic")
        let (session, _) = try await start(daemon)
        defer { Task { await session.end() } }
        daemon.edit { $0.delays["PUT /rest/config/folders/pics"] = 0.3 }
        async let first: Void = session.accept(offer("pics", from: FakeDaemon.a), path: "/Users/me/Pics", password: nil)
        try await Task.sleep(for: .milliseconds(100))
        try await session.accept(offer("pics", from: FakeDaemon.b), path: "/Users/me/Pics", password: nil)
        try await first
        #expect(daemon.members(of: "pics") == [FakeDaemon.a.rawValue, FakeDaemon.b.rawValue])
    }

    /// Everything that is shared with the server later would be encrypted there.
    @Test func aServerIsStillTrustedIfItsEncryptedFolderCannotBeAdded() async throws {
        let daemon = try await FakeDaemon("box")
        daemon.edit { $0.folders = [] }
        let (session, _) = try await start(daemon)
        defer { Task { await session.end() } }
        daemon.edit { $0.failures["PUT /rest/config/folders/vault"] = 1 }
        await #expect(throws: SyncthingError.self) { try await session.accept(offer("vault", from: FakeDaemon.a, encrypted: true), path: "/Users/me/Vault", password: "secret") }
        #expect(daemon.edit { $0.devices[0].untrusted } == false)
        #expect(await session.makeSnapshot().servers.first?.isUntrusted == false)
        try await session.accept(offer("vault", from: FakeDaemon.a, encrypted: true), path: "/Users/me/Vault", password: "secret")
        #expect(daemon.edit { $0.devices[0].untrusted } == true)
    }

    /// Whoever hears that it failed tries again, and then there are two.
    @Test func aFolderThatWasAddedIsNoFailure() async throws {
        let daemon = try await FakeDaemon("box")
        let (session, _) = try await start(daemon)
        defer { Task { await session.end() } }
        daemon.edit { $0.failures["GET /rest/config"] = 1000 }
        try await session.addFolder(FolderDraft(id: "pics", label: "Pictures", path: "/Users/me/Pics", serverIDs: [FakeDaemon.a]))
        daemon.edit { $0.failures = [:] }
        #expect(daemon.members(of: "pics") == [FakeDaemon.a.rawValue])
        try await waitUntil("it shows up") { await session.makeSnapshot().folder("pics") != nil }
    }

    // MARK: Somebody else's Syncthing

    /// Without a Syncthing of its own, setting one up is what helps. Trying again never would.
    @Test(arguments: [true, false])
    func aStrangerOnThePort(isInstalled: Bool) async throws {
        let daemon = try await FakeDaemon("box")
        daemon.edit { $0.refusesKey = true }
        let session = SyncSession(host: FakeHost(daemon: daemon, hasEngine: isInstalled), provisioner: FakeProvisioner(), memoryFile: nil, watchesSystem: false)
        defer { Task { await session.end() } }
        await Watcher().follow(session)
        try await waitUntil("it knows what's going on") { await session.phase == (isInstalled ? .failed(.accessDenied) : .notInstalled) }
    }

    // MARK: Numbers

    /// Syncthing says that it's done, and that a server has everything, while older answers are still on their way.
    @Test func anOldAnswerDoesNotReplaceAnEvent() async throws {
        let daemon = try await FakeDaemon("box")
        let done: FakeDaemon.Object = ["completion": 100, "globalBytes": 1000, "needBytes": 0, "needItems": 0, "remoteState": "valid"]
        let (session, watcher) = try await start(daemon)
        defer { Task { await session.end() } }
        try await waitUntil("everything is fine") { await watcher.headlines.last == "Up to date" }
        try await Task.sleep(for: .seconds(1))
        daemon.edit {
            $0.status = ["state": "scanning", "globalBytes": 2000, "globalFiles": 20, "errors": 0]
            $0.completion[FakeDaemon.a] = done.merging(["completion": 50, "needBytes": 500, "needItems": 5]) { $1 }
            $0.travels["GET /rest/db/completion"] = [0.8]
        }
        let client = try #require(await session.client)
        async let fetched: Void = session.fetch([.folder("docs")], client)
        try await Task.sleep(for: .milliseconds(300))
        daemon.edit {
            $0.completion[FakeDaemon.a] = done
            $0.emit("StateChanged", ["folder": "docs", "from": "idle", "to": "scanning"])
            $0.emit("StateChanged", ["folder": "docs", "from": "scanning", "to": "idle"])
            $0.emit("FolderCompletion", done.merging(["folder": "docs", "device": FakeDaemon.a.rawValue]) { $1 })
        }
        try await fetched
        let snapshot = await session.makeSnapshot()
        #expect(snapshot.servers[0].pendingItems == 0 && snapshot.folders[0].state == .upToDate)
        #expect(snapshot.folders[0].totalFiles == 20, "what no event has said is still news")
    }

    /// One server needs thousands of files and the other two. Both lists have to say which ones.
    @Test func aLongListForOneServerDoesNotHideWhatAnotherIsMissing() async throws {
        let daemon = try await FakeDaemon("box", "attic")
        daemon.edit { daemon in
            daemon.status = ["state": "syncing", "globalBytes": 1_000_000, "globalFiles": 5000, "needBytes": 3000, "needFiles": 3, "errors": 0]
            daemon.need = (0..<3).map { ["name": "theirs\($0)", "size": 1000] }
            for (id, count) in [(FakeDaemon.a, 4000), (FakeDaemon.b, 2)] {
                daemon.completion[id] = ["completion": 50, "globalBytes": 1_000_000, "needBytes": count * 100, "needItems": count, "remoteState": "valid"]
                daemon.remoteNeed[id] = (0..<count).map { ["name": "mine\($0)", "size": 100] }
            }
        }
        let (session, _) = try await start(daemon)
        defer { Task { await session.end() } }
        try await waitUntil("the numbers are here") { await session.makeSnapshot().servers.map(\.pendingItems) == [4000, 2] }
        // The order of a dictionary is different each time.
        for limit in [500, 500, 500, 2] {
            let items = try await session.pendingItems(limit: limit)
            #expect(items.count { $0.destination == nil } == min(limit, 3))
            #expect(items.count { $0.destination == FakeDaemon.a } == limit)
            #expect(items.filter { $0.destination == FakeDaemon.b }.map(\.path) == ["mine0", "mine1"])
            #expect(items.last?.destination == FakeDaemon.b, "in the order of the servers")
        }
    }

    @Test func thePercentageStandsStillWhileNothingMoves() async throws {
        let daemon = try await FakeDaemon("box", "attic")
        daemon.edit { daemon in
            daemon.status = ["state": "syncing", "globalBytes": 10_000_000_000, "globalFiles": 1000, "needBytes": 1_000_000_000, "needFiles": 100, "errors": 0]
            for device in daemon.devices { daemon.completion[device.id] = ["completion": 80, "globalBytes": 10_000_000_000, "needBytes": 2_000_000_000, "needItems": 50, "remoteState": "valid"] }
            daemon.need = (0..<100).map { ["name": "new\($0)", "size": 10_000_000] }
            for device in daemon.devices { daemon.remoteNeed[device.id] = (0..<50).map { ["name": "mine\($0)", "size": 40_000_000] } }
            daemon.delays = ["GET /rest/db/need": 0.03, "GET /rest/db/remoteneed": 0.03]
        }
        let (session, watcher) = try await start(daemon)
        defer { Task { await session.end() } }
        await session.setAttentive(true)
        for _ in 0..<25 {
            daemon.summarize()
            try await Task.sleep(for: .milliseconds(300))
        }
        let shown = await watcher.seen.compactMap(\.transfer.progress).map { Int($0 * 100) }
        #expect(!shown.isEmpty && (shown.max() ?? 0) <= 1, "\(shown)")
    }

    @Test func aQuietMacHasNothingToDo() async throws {
        let daemon = try await FakeDaemon("box", "attic")
        let file = daemon.home.appending(path: "session.json")
        let (session, watcher) = try await start(daemon, memory: file)
        defer { Task { await session.end() } }
        try await waitUntil("everything is fine") { await watcher.headlines.last == "Up to date" }
        try await Task.sleep(for: .seconds(4))
        await session.saveMemory(force: true)
        await watcher.clear()
        let before = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.systemFileNumber] as? Int
        // Somebody is looking, so everything is asked for every second.
        await session.setAttentive(true)
        try await Task.sleep(for: .seconds(8))
        await session.saveMemory(force: true)
        #expect(await watcher.seen.isEmpty)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.systemFileNumber] as? Int == before)
    }
}
