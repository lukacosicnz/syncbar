import Foundation
import SyncthingKit
import Testing
@testable import EngineKit

/// The life of one real launch agent, with `SYNCBAR_TEST_LAUNCHD=/path/to/some/folder`. Takes about a minute,
/// nearly all of it spent waiting for launchd, which leaves ten seconds between two starts.
///
/// macOS announces the new background item to whoever is logged in. This Syncthing talks to nobody outside this
/// Mac, and all its files are in that folder except for the plist, which has to be where launchd looks.
/// Should the test be killed halfway, this cleans up after it:
///
///     launchctl bootout gui/$UID/com.lukacosic.syncbar.enginekit-test
///     rm ~/Library/LaunchAgents/com.lukacosic.syncbar.enginekit-test.plist
@Suite(.enabled(if: Official.launchdFolder != nil && Official.binary != nil)) struct LiveTests {
    private let sandbox: Sandbox
    private let engine: EngineManager
    private var agent: LaunchAgent { engine.agent }

    init() throws {
        sandbox = try Sandbox(in: #require(Official.launchdFolder))
        var paths = sandbox.paths(label: "com.lukacosic.syncbar.enginekit-test")
        paths.agentPlist = EngineDiscovery.agentsDirectory.appending(path: "\(paths.label).plist")
        engine = EngineManager(paths: paths)
    }

    @Test(.timeLimit(.minutes(4))) func aDaemonsLife() async throws {
        do { try await live() } catch { Issue.record(error) }
        try await engine.remove() // Whatever happened, nothing stays behind.
        #expect(await agent.status() == .notInstalled)
        #expect(await !agent.isLoaded)
        #expect(!engine.paths.agentPlist.exists && sandbox.files() == ["home"])
    }

    private func live() async throws {
        let port = try prepare()

        // Start, twice.
        let start = ContinuousClock.now
        try await agent.start()
        var pid = try await daemon()
        #expect(start.duration(to: .now) < .seconds(10))
        try await agent.start()
        #expect(await agent.status() == .running(pid: pid), "still the same process")

        // A crash and a restart from the web interface bring it back.
        kill(pid, SIGKILL)
        pid = try await daemon(replacing: pid)
        try await client().restart()
        pid = try await daemon(replacing: pid)

        // A shutdown from there doesn't, not even after the ten seconds are over.
        try await client().shutdown()
        try await wait(for: .idle)
        try await Task.sleep(for: .seconds(11))
        #expect(await agent.status() == .idle)
        #expect(engine.diagnosis() == nil)

        // Stop
        try await agent.start()
        pid = try await daemon(replacing: pid)
        let stop = ContinuousClock.now
        try await agent.stop()
        #expect(stop.duration(to: .now) < .seconds(10))
        #expect(await agent.status() == .notLoaded)
        #expect(kill(pid, 0) != 0 && !HomeLock.isHeld(in: engine.paths.home), "gone, not just going")
        #expect(try await !agent.resumeIfInterrupted(), "stopped on purpose")

        // Someone else has the port.
        let intruder = try Listener(on: "127.0.0.1", port: port)
        defer { intruder.close() }
        try await agent.start()
        try await wait(for: .failing(exitCode: 1))
        #expect(engine.diagnosis() == .portInUse(port))
        #expect(try await engine.moveToFreePort() != port)
        pid = try await daemon()
        #expect(engine.diagnosis() == nil)

        // A binary replaced under the running daemon, as Syncthing does when it updates itself.
        let update = sandbox("Engine/update")
        try FileManager.default.copyItem(at: engine.paths.binary, to: update)
        try SafeFile.rename(update, to: engine.paths.binary)
        try await client().restart()
        pid = try await daemon(replacing: pid)

        try await engine.resetIndex()
        pid = try await daemon(replacing: pid)
        #expect(sandbox.files(in: "home").count { $0.hasPrefix("index-v2") } == 2, "the new one and its backup")

        try await agent.restart()
        pid = try await daemon(replacing: pid)

        // The app is ended in the middle of the next restart, and launched again.
        try await agent.unload()
        #expect(await agent.status() == .notLoaded)
        #expect(try await agent.resumeIfInterrupted())
        try await daemon(replacing: pid)
    }

    /// Sets everything up except for the start, and returns the port of the web interface.
    private func prepare() throws -> Int {
        let port = try #require(FreePort.find(avoiding: nil, in: 28600...28699))
        try FileManager.default.createDirectory(at: engine.paths.binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: #require(Official.binary), to: engine.paths.binary)
        try PlainNode.prepare(engine.paths.home, with: engine.paths.binary, guiPort: port)
        #expect(try engine.refreshPlist())
        return port
    }

    private func client() throws -> SyncthingClient {
        SyncthingClient(endpoint: try #require(try SyncthingConfigFile(home: engine.paths.home).endpoint))
    }

    /// Waits until launchd runs a process other than `old` and Syncthing answers.
    @discardableResult
    private func daemon(replacing old: pid_t? = nil) async throws -> pid_t {
        for _ in 0..<400 {
            if case .running(let pid) = await agent.status(), pid != old, (try? await client().status()) != nil { return pid }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw EngineError.launchFailed("No answer. Its log ends with:\n\(engine.logTail(lines: 10))")
    }

    private func wait(for status: LaunchAgentStatus) async throws {
        for _ in 0..<200 {
            if await agent.status() == status { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw EngineError.launchFailed("It is \(await agent.status()) and not \(status).")
    }
}
