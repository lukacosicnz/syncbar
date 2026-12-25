import Foundation
import Testing
@testable import EngineKit

@Suite struct LaunchAgentStatusTests {
    private let sandbox: Sandbox
    private let plist: URL

    init() throws {
        sandbox = try Sandbox()
        plist = try sandbox.writeAgent("agent")
    }

    private func status(_ prepare: (inout FakeLaunchd.State) -> Void) async -> LaunchAgentStatus {
        await FakeLaunchd(prepare).agent(plist: plist).status()
    }

    @Test func coversEverySituation() async {
        #expect(await FakeLaunchd().agent(plist: sandbox("nowhere.plist")).status() == .notInstalled)
        #expect(await status { _ in } == .notLoaded)
        #expect(await status { $0.isBlocked = true } == .blocked)
        #expect(await status { $0.job = .init(pid: 77) } == .running(pid: 77))
        #expect(await status { $0.job = .init(pid: nil, lastExit: "last exit code = 0") } == .idle)
        #expect(await status { $0.job = .init(pid: nil, lastExit: "last exit code = 1") } == .failing(exitCode: 1))
        #expect(await status { $0.job = .init(pid: nil, lastExit: "last exit code = 78: EX_CONFIG") } == .failing(exitCode: 78))
        #expect(await status { $0.job = .init(pid: nil, lastExit: "last terminating signal = Killed: 9") } == .failing(exitCode: nil))
    }

    @Test(arguments: [3, 4]) func aRequestedRestartIsNoFailure(_ code: Int) async {
        #expect(await status { $0.job = .init(pid: nil, runs: 2, lastExit: "last exit code = \(code)") } == .idle)
        #expect(await status { $0.job = .init(pid: 77, runs: 3, lastExit: "last exit code = \(code)"); $0.age = 0.1 } == .running(pid: 77))
    }

    @Test func runningWinsOverEverythingElse() async {
        #expect(await status { $0.job = .init(pid: 77); $0.isBlocked = true } == .running(pid: 77), "switched off just now, still syncing")
        let orphan = FakeLaunchd { $0.job = .init(pid: 77) }
        #expect(await orphan.agent(plist: sandbox("deleted.plist")).status() == .running(pid: 77))
    }

    @Test func aSingleCrashIsNotReportedAsFailing() async {
        // launchd has already started it again.
        #expect(await status { $0.job = .init(pid: 77, runs: 2, lastExit: "last exit code = 2"); $0.age = 0.1 } == .running(pid: 77))
    }

    @Test func aCrashLoopDoesNotFlicker() async {
        let launchd = FakeLaunchd { $0.job = .init(pid: nil, runs: 4, lastExit: "last exit code = 1"); $0.age = 0.3 }
        let agent = launchd.agent(plist: plist)
        #expect(await agent.status() == .failing(exitCode: 1))
        // The next attempt is under way and about to fail as well.
        launchd.state.withLock { $0.job?.pid = 80 }
        #expect(await agent.status() == .failing(exitCode: 1))
        // This one has lasted longer than any attempt that fails.
        launchd.state.withLock { $0.age = 5 }
        #expect(await agent.status() == .running(pid: 80))
        launchd.state.withLock { $0.age = 0.3 }
        #expect(await agent.status() == .running(pid: 80), "it recovered, so the past is forgotten")
    }

    @Test func noAnswerIsNotTakenForStopped() async {
        let agent = LaunchAgent(label: "x", plist: plist, log: nil, launchd: Launchd(run: { _ in .init(status: 137, text: "") }, isBlocked: { _ in false }, age: { _ in nil }, pause: { _ in }))
        await #expect(throws: EngineError.didNotStop) { try await agent.stop() }
    }
}

@Suite struct LaunchAgentControlTests {
    private let sandbox: Sandbox
    private let plist: URL

    init() throws {
        sandbox = try Sandbox()
        plist = try sandbox.writeAgent("agent")
    }

    // MARK: Start

    @Test func startsAnAgentThatWasStopped() async throws {
        let launchd = FakeLaunchd { $0.isDisabled = true }
        try await launchd.agent(plist: plist).start()
        #expect(launchd.calls == ["enable", "bootstrap"] && !launchd.isDisabled)
        #expect(await launchd.agent(plist: plist).status() == .running(pid: 501))
    }

    @Test func leavesARunningAgentAlone() async throws {
        let launchd = FakeLaunchd { $0.job = .init(pid: 77) }
        try await launchd.agent(plist: plist).start()
        #expect(await launchd.agent(plist: plist).status() == .running(pid: 77))
        #expect(launchd.calls == ["enable"])
    }

    @Test(arguments: ["last exit code = 0", "last exit code = 1", "last terminating signal = Killed: 9"])
    func loadsAnIdleOrFailingAgentAnew(_ exit: String) async throws {
        let launchd = FakeLaunchd { $0.job = .init(pid: nil, runs: 9, lastExit: exit) }
        try await launchd.agent(plist: plist).start()
        #expect(launchd.calls == ["enable", "bootout", "bootstrap"], "kickstart would wait out the ten seconds")
        #expect(launchd.state.withLock { $0.job?.pid } != nil)
    }

    @Test func waitsForTheOldProcessBeforeLoadingAgain() async throws {
        // Someone else is stopping it. Loading now would fail with error 5, kickstart would be ignored.
        let launchd = FakeLaunchd { $0.job = .init(pid: 77, remainingLooks: 30) }
        try await launchd.agent(plist: plist).start()
        #expect(launchd.calls == ["enable", "bootstrap"])
        #expect(launchd.state.withLock { $0.job?.pid } == 501)
    }

    @Test(arguments: [[5], [36], [5, 36, 5]] as [[Int32]])
    func triesAgainWhenLaunchdIsNotReady(_ failures: [Int32]) async throws {
        let launchd = FakeLaunchd { $0.bootstrapFailures = failures }
        try await launchd.agent(plist: plist).start()
        #expect(launchd.calls.count { $0 == "bootstrap" } == failures.count + 1)
        #expect(launchd.isLoaded)
    }

    @Test func saysWhenTheUserSwitchedItOff() async {
        let launchd = FakeLaunchd { $0.isBlocked = true }
        await #expect(throws: EngineError.blockedInSystemSettings) { try await launchd.agent(plist: plist).start() }
        #expect(launchd.calls.isEmpty)
        await #expect(throws: EngineError.blockedInSystemSettings) { try await launchd.agent(plist: plist).restart() }
    }

    @Test func noticesThatLaunchdDroppedTheJobAfterClaimingSuccess() async {
        let launchd = FakeLaunchd { $0.isBlockedAfterLoading = true }
        await #expect(throws: EngineError.blockedInSystemSettings) { try await launchd.agent(plist: plist).start() }
    }

    @Test func explainsWhyLaunchdRefuses() async throws {
        func message(_ plist: URL) async -> String {
            let launchd = FakeLaunchd(label: "agent") { $0.bootstrapFailures = Array(repeating: 5, count: 99) }
            do { try await launchd.agent(plist: plist).start() } catch { return error.localizedDescription }
            return "started"
        }
        #expect(await message(plist).contains("launchd says: Bootstrap failed: 5: Input/output error."))
        #expect(await message(sandbox("gone.plist")).contains("“gone.plist” is missing"))
        #expect(try await message(sandbox.write("nonsense", to: "bad.plist")).contains("“bad.plist” is damaged"))
        #expect(try await message(sandbox.writeAgent("agent", arguments: ["/nowhere/syncthing"], fileName: "empty")).contains("“/nowhere/syncthing” is missing"))
        setxattr(plist.path, "com.apple.quarantine", "0081;0;Safari;", 14, 0, 0)
        #expect(await message(plist).contains("downloaded from the internet"))
    }

    @Test func aDaemonThatFailsRightAwayStillCountsAsStarted() async throws {
        // launchd has done its part. What went wrong is for `status()` and `diagnosis()` to tell.
        let launchd = FakeLaunchd { $0.exit = "last exit code = 1" }
        try await launchd.agent(plist: plist).start()
        #expect(await launchd.agent(plist: plist).status() == .failing(exitCode: 1))
    }

    @Test func kicksAnAgentThatDoesNotRunWhenLoaded() async throws {
        let launchd = FakeLaunchd { $0.waitsForKickstart = true }
        try await launchd.agent(plist: plist).start()
        #expect(launchd.calls == ["enable", "bootstrap", "kickstart"])
        #expect(launchd.state.withLock { $0.job?.pid } != nil)
    }

    @Test func finishesEvenWhenCancelled() async throws {
        let launchd = FakeLaunchd { $0.job = .init(pid: 77, remainingLooks: 5) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await launchd.agent(plist: plist).start()
        }
        try await task.value
        #expect(launchd.state.withLock { $0.job?.pid } == 501)
    }

    // MARK: Stop

    @Test func stopsForGood() async throws {
        let launchd = FakeLaunchd { $0.job = .init(pid: 77); $0.shutdownLooks = 40 }
        let agent = launchd.agent(plist: plist)
        try await agent.stop()
        #expect(launchd.calls == ["disable", "bootout"] && !launchd.isLoaded && launchd.isDisabled)
        #expect(await agent.status() == .notLoaded)
        try await agent.stop()
        #expect(launchd.calls == ["disable", "bootout", "disable"], "nothing left to unload")
    }

    @Test func leavesNoTraceOfAnAgentThatDoesNotExist() async throws {
        let launchd = FakeLaunchd()
        try await launchd.agent(plist: sandbox("nowhere.plist")).stop()
        #expect(launchd.calls.isEmpty)
    }

    @Test func givesUpOnAProcessThatWontQuit() async {
        let launchd = FakeLaunchd { $0.job = .init(pid: 77); $0.shutdownLooks = .max }
        await #expect(throws: EngineError.didNotStop) { try await launchd.agent(plist: plist).stop() }
        #expect(launchd.state.withLock { $0.pauses } >= 600, "a minute, in steps of a tenth of a second")
    }

    // MARK: Restart

    @Test func restartsAHealthyDaemonInOneRequest() async throws {
        let launchd = FakeLaunchd { $0.job = .init(pid: 77) }
        try FileManager.default.setAttributes([.modificationDate: Date.now - 7200], ofItemAtPath: plist.path)
        try await launchd.agent(plist: plist).restart()
        #expect(launchd.calls == ["enable", "kickstart -k"])
        #expect(launchd.state.withLock { $0.job?.pid } == 501)
    }

    @Test func loadsAChangedPlistWhenRestarting() async throws {
        let launchd = FakeLaunchd { $0.job = .init(pid: 77) } // Running for an hour, the plist is brand new.
        try await launchd.agent(plist: plist).restart()
        #expect(launchd.calls == ["enable", "bootout", "bootstrap"])
    }

    /// The process is younger than the plist, but launchd started it with the definition it had loaded before that.
    @Test func loadsAChangedPlistEvenAfterACrash() async throws {
        let launchd = FakeLaunchd { $0.job = .init(pid: 77, runs: 2) }
        try FileManager.default.setAttributes([.modificationDate: Date.now - 7200], ofItemAtPath: plist.path)
        try await launchd.agent(plist: plist).restart()
        #expect(launchd.calls == ["enable", "bootout", "bootstrap"])
    }

    @Test func doesNotMakeANewDaemonWaitTenSeconds() async throws {
        let launchd = FakeLaunchd { $0.job = .init(pid: 77); $0.age = 4 }
        try FileManager.default.setAttributes([.modificationDate: Date.now - 7200], ofItemAtPath: plist.path)
        try await launchd.agent(plist: plist).restart()
        #expect(launchd.calls == ["enable", "bootout", "bootstrap"])
    }

    @Test func restartStartsWhatWasNotRunning() async throws {
        for job in [nil, FakeLaunchd.Job(pid: nil, lastExit: "last exit code = 1"), FakeLaunchd.Job(pid: 77, remainingLooks: 4)] {
            let launchd = FakeLaunchd { $0.job = job; $0.isDisabled = true }
            try await launchd.agent(plist: plist).restart()
            #expect(launchd.state.withLock { $0.job?.pid } == 501 && !launchd.isDisabled)
        }
    }

    // MARK: Interruptions

    @Test func picksUpWhereAnEndedAppLeftOff() async throws {
        // Taken out of launchd for an update, and then the app was gone.
        for wasStoppedBefore in [false, true] {
            let launchd = FakeLaunchd()
            let agent = launchd.agent(plist: plist)
            if wasStoppedBefore {
                try await agent.stop()
                try await agent.start()
                try await agent.unload()
            }
            #expect(try await agent.resumeIfInterrupted())
            #expect(launchd.state.withLock { $0.job?.pid } != nil)
            #expect(try await !agent.resumeIfInterrupted(), "all is well now")
        }
    }

    @Test func respectsThatSomeoneStoppedIt() async throws {
        let launchd = FakeLaunchd { $0.job = .init(pid: 77) }
        let agent = launchd.agent(plist: plist)
        try await agent.stop()
        #expect(try await !agent.resumeIfInterrupted())
        #expect(!launchd.isLoaded && launchd.isDisabled)

        let shutDown = FakeLaunchd { $0.job = .init(pid: nil, lastExit: "last exit code = 0") }
        #expect(try await !shutDown.agent(plist: plist).resumeIfInterrupted(), "from the web interface")
        #expect(try await !FakeLaunchd { $0.isBlocked = true }.agent(plist: plist).resumeIfInterrupted())
        #expect(try await !FakeLaunchd().agent(plist: sandbox("nowhere.plist")).resumeIfInterrupted())
        // No answer about what is switched off.
        let mute = Launchd(run: { .init(status: $0.arguments.first == "print" ? 113 : 112, text: "") }, isBlocked: { _ in false }, age: { _ in nil }, pause: { _ in })
        #expect(try await !LaunchAgent(label: "x", plist: plist, log: nil, launchd: mute).resumeIfInterrupted())
    }

    // MARK: Log

    @Test func setsABigLogAsideBeforeStarting() async throws {
        let log = try sandbox.write(String(repeating: "x", count: EngineLog.sizeLimit + 1), to: "Logs/syncthing.log")
        let launchd = FakeLaunchd()
        let agent = launchd.agent(plist: plist, log: log)
        try await agent.start()
        #expect(sandbox.files(in: "Logs") == ["syncthing.log.1"])

        try sandbox.write("short", to: "Logs/syncthing.log")
        try await agent.restart()
        #expect(sandbox.files(in: "Logs") == ["syncthing.log", "syncthing.log.1"] && log.text == "short")
    }

    @Test func neverMovesTheLogOfARunningDaemon() async throws {
        let log = try sandbox.write(String(repeating: "x", count: EngineLog.sizeLimit + 1), to: "Logs/syncthing.log")
        try FileManager.default.setAttributes([.modificationDate: Date.now - 7200], ofItemAtPath: plist.path)
        let launchd = FakeLaunchd { $0.job = .init(pid: 77) }
        try await launchd.agent(plist: plist, log: log).start()
        #expect(log.exists)
        try await launchd.agent(plist: plist, log: log).restart()
        #expect(launchd.calls.suffix(2) == ["bootout", "bootstrap"] && !log.exists, "a restart is the moment to do it")
    }
}
