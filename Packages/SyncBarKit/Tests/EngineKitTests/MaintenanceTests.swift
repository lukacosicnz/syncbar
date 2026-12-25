import Foundation
import SyncthingKit
import Testing
@testable import EngineKit

@Suite struct MaintenanceTests {
    private let sandbox: Sandbox
    private let launchd: FakeLaunchd
    private let manager: EngineManager
    private var file: URL { sandbox("home/config.xml") }

    init() throws {
        sandbox = try Sandbox()
        launchd = FakeLaunchd { $0.job = .init(pid: 77) }
        manager = EngineManager(paths: sandbox.paths(label: launchd.label), launchd: launchd.launchd)
        try sandbox.writeFakeBinary()
        _ = try manager.refreshPlist()
        try sandbox.write(configuration(), to: "home/config.xml")
    }

    // MARK: Port

    @Test(arguments: [("127.0.0.1:8384", "127.0.0.1"), ("0.0.0.0:8384", "0.0.0.0"), (":8384", ""), ("[::1]:8384", "[::1]"), ("[fe80::1%en0]:8384", "[fe80::1%en0]"),
                      ("my-mac.local:8384", "my-mac.local"), ("/var/run/syncthing.sock", "127.0.0.1"), ("", "127.0.0.1"), ("what is this:1", "127.0.0.1")])
    func movesOnlyThePort(_ address: String, _ host: String) async throws {
        try sandbox.write(configuration(guiAddress: address), to: "home/config.xml")
        let port = try await manager.moveToFreePort()
        #expect((8385...8484).contains(port))
        #expect(file.text == configuration(guiAddress: "\(host):\(port)") && file.permissions == 0o600)
        #expect(launchd.calls == ["bootout", "enable", "bootstrap"])
    }

    @Test func followsALinkedConfiguration() async throws {
        let real = try sandbox.write(configuration(), to: "dotfiles/syncthing.xml")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: real)
        let port = try await manager.moveToFreePort()
        #expect(real.text == configuration(guiAddress: "127.0.0.1:\(port)"))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == real.path)
    }

    @Test func leavesABrokenConfigurationAloneAndTheDaemonOn() async throws {
        for (content, complaint) in [("<configuration><broken", "is damaged"), (nil, "can’t be read")] as [(String?, String)] {
            if let content { try sandbox.write(content, to: "home/config.xml") } else { try FileManager.default.removeItem(at: file) }
            let error = await #expect(throws: EngineError.self) { try await manager.moveToFreePort() }
            #expect(error?.localizedDescription.contains(complaint) == true)
            #expect(file.text == content)
            #expect(launchd.state.withLock { $0.job?.pid } != nil, "running before, running after")
        }
    }

    // MARK: Index

    @Test func setsTheIndexAsideAndKeepsOnlyTheNewestBackup() async throws {
        for index in ["index-v2", "index-v0.14.0.db"] { try sandbox.write("rows", to: "home/\(index)/main.db") }
        try sandbox.write("older", to: "home/index-v2.backup-2026-01-02-030405/main.db")
        try sandbox.write("keep", to: "home/index-v2.my-own-copy/main.db")
        try sandbox.write("key", to: "home/key.pem")
        try await manager.resetIndex()

        let files = sandbox.files(in: "home").filter { $0 != "syncthing.lock" }
        #expect(files.count == 5 && Set(files).isSuperset(of: ["config.xml", "key.pem", "index-v2.my-own-copy"]))
        let backup = try #require(files.first { $0.hasPrefix("index-v2.backup-") })
        #expect(backup.wholeMatch(of: /index-v2\.backup-\d{4}-\d\d-\d\d-\d{6}/) != nil && backup != "index-v2.backup-2026-01-02-030405")
        #expect(sandbox("home/\(backup)/main.db").text == "rows")
        #expect(files.contains { $0.hasPrefix("index-v0.14.0.db.backup-") })
        #expect(launchd.calls == ["bootout", "enable", "bootstrap"])
    }

    @Test func startsEvenWithoutAnIndex() async throws {
        launchd.state.withLock { $0.job = nil }
        try await manager.resetIndex()
        #expect(launchd.isLoaded)
    }

    // MARK: Removing

    @Test func removesEverythingOfOursAndNothingElse() async throws {
        try sandbox.write("previous", to: "Engine/syncthing.old")
        for log in ["syncthing.log", "syncthing.log.1"] { try sandbox.write("log", to: "Logs/\(log)") }
        try sandbox.writeAgent("somebody.else")
        try sandbox.write("rows", to: "home/index-v2/main.db")
        launchd.state.withLock { $0.isDisabled = true } // Stopped once, some time ago.

        try await manager.remove()
        #expect(sandbox.files() == ["LaunchAgents", "home"])
        #expect(sandbox.files(in: "LaunchAgents") == ["somebody.else.plist"])
        #expect(sandbox.files(in: "home") == ["config.xml", "index-v2"])
        #expect(!launchd.isLoaded && !launchd.isDisabled, "nothing keeps a later installation from starting")
        #expect(!manager.isInstalled)
        #expect(await manager.agent.status() == .notInstalled)
        try await manager.remove()
    }

    @Test func removesNothingWhileTheDaemonStillRuns() async throws {
        launchd.state.withLock { $0.shutdownLooks = .max }
        await #expect(throws: EngineError.didNotStop) { try await manager.remove() }
        #expect(manager.isInstalled)
    }

    @Test func reportsWhatTheLogSays() throws {
        #expect(manager.diagnosis() == nil && manager.logTail(lines: 5).isEmpty)
        try sandbox.write("2026-12-25 20:03:35 ERR Failed to acquire lock: is another Syncthing instance already running? (log.pkg=main)\n", to: "Logs/syncthing.log")
        #expect(manager.diagnosis() == .lockedByAnotherInstance)
        #expect(manager.logTail(lines: 5).hasPrefix("2026-12-25"))
    }
}
