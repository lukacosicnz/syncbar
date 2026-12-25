import Foundation
import SyncthingKit
import Testing
@testable import EngineKit

@Suite struct DiscoveryTests {
    private let sandbox: Sandbox
    private let own = "com.example.syncbar.syncthing"
    private var agents: URL { sandbox("LaunchAgents") }

    init() throws { sandbox = try Sandbox() }

    private func discover(_ launchd: FakeLaunchd? = nil) async -> ExistingEngine? {
        await EngineDiscovery.existingEngine(ownLabel: own, home: sandbox("home"), agentsDirectory: agents, launchd: (launchd ?? FakeLaunchd(label: own)).launchd)
    }
    /// Port 9 is never in use, so nobody answers there.
    private func configure(_ home: String = "home", address: String = "127.0.0.1:9") throws { try sandbox.write(configuration(guiAddress: address), to: "\(home)/config.xml") }

    @Test func findsNothingOnAFreshMac() async throws {
        #expect(await discover() == nil)
        // An agent that has never run anything yet isn't a setup either.
        try sandbox.writeAgent("sh.brew.syncthing", arguments: ["/opt/homebrew/opt/syncthing/bin/syncthing", "--no-browser", "--no-restart"])
        #expect(await discover() == nil)
    }

    @Test(arguments: [
        ("homebrew.mxcl.syncthing", "/opt/homebrew/opt/syncthing/bin/syncthing", "Homebrew"),
        ("sh.brew.syncthing", "/opt/homebrew/opt/syncthing/bin/syncthing", "Homebrew"),
        ("com.github.syncthing.agent", "/usr/local/bin/syncthing", "Syncthing for macOS"),
        ("com.github.xor-gate.syncthing-macosx", "/Applications/Syncthing.app/Contents/MacOS/Syncthing", "Syncthing for macOS"),
        ("com.example.login", "/Applications/Syncthing.app/Contents/Resources/syncthing/syncthing", "Syncthing for macOS"),
        ("net.syncthing.syncthing", "/Users/sam/bin/syncthing", "net.syncthing.syncthing"),
    ])
    func recognizesWhoRunsIt(_ label: String, _ program: String, _ name: String) async throws {
        try configure()
        try sandbox.writeAgent(label, arguments: [program, "--no-browser"])
        try sandbox.writeAgent("com.dropbox.agent", arguments: ["/usr/bin/true", "syncthing"])
        try sandbox.writeAgent("com.backup.syncthing", arguments: ["/usr/bin/rsync", "-a", "/Users/sam/syncthing", "/Volumes/Backup"])
        try sandbox.write("nonsense", to: "LaunchAgents/broken.plist")
        #expect(await discover() == ExistingEngine(home: sandbox("home"), version: nil, isRunning: false, manager: .launchAgent(label: label, name: name)))
    }

    @Test func readsTheProgramKeyToo() async throws {
        try configure()
        try sandbox.writeAgent("custom", arguments: ["st"], more: ["Program": "/Users/sam/bin/syncthing"])
        #expect(await discover()?.manager == .launchAgent(label: "custom", name: "custom"))
    }

    @Test func reportsASetupThatNobodyRuns() async throws {
        try configure()
        #expect(await discover() == ExistingEngine(home: sandbox("home"), version: nil, isRunning: false, manager: .unknown))
    }

    @Test func doesNotMistakeOurOwnForSomebodyElse() async throws {
        try configure()
        try sandbox.writeAgent(own, arguments: [sandbox("Engine/syncthing").path, "serve", "--home=\(sandbox("home").path)"])
        #expect(await discover() == nil, "ours, stopped")
        #expect(await discover(FakeLaunchd(label: own) { $0.job = .init(pid: 77) }) == nil, "ours, running")
        try sandbox.writeAgent("sh.brew.syncthing", arguments: ["/opt/homebrew/opt/syncthing/bin/syncthing"])
        let homebrew = await discover(FakeLaunchd(label: own) { $0.job = .init(pid: 77) })
        #expect(homebrew?.manager == .launchAgent(label: "sh.brew.syncthing", name: "Homebrew") && homebrew?.isRunning == false)
    }

    @Test(arguments: [["--home=HOME"], ["--home", "HOME"], ["-home", "HOME"], ["serve", "-H", "HOME"], ["--config=HOME", "--data=/tmp"]])
    func followsAnAgentToItsOwnHome(_ arguments: [String]) async throws {
        let other = sandbox("elsewhere").path
        try configure("elsewhere")
        try sandbox.writeAgent("custom", arguments: ["/Users/sam/bin/syncthing"] + arguments.map { $0.replacing("HOME", with: other) })
        #expect(await discover()?.home.path == other)
        // Whoever runs the standard home is the better match.
        try configure()
        try sandbox.writeAgent("sh.brew.syncthing", arguments: ["/opt/homebrew/opt/syncthing/bin/syncthing"])
        #expect(await discover()?.manager == .launchAgent(label: "sh.brew.syncthing", name: "Homebrew"))
    }

    @Test func readsTheHomeFromTheEnvironment() async throws {
        try configure("elsewhere")
        try sandbox.writeAgent("custom", arguments: ["/Users/sam/bin/syncthing"], environment: ["STHOMEDIR": sandbox("elsewhere").path])
        #expect(await discover()?.home.path == sandbox("elsewhere").path)
    }

    @Test func findsPlistsByLabel() throws {
        let homebrew = try sandbox.writeAgent("homebrew.mxcl.syncthing")
        let renamed = try sandbox.writeAgent("custom", fileName: "my agent")
        try sandbox.writeAgent("something else", fileName: "liar")
        #expect(EngineDiscovery.plist(forLabel: "homebrew.mxcl.syncthing", in: agents)?.path == homebrew.path)
        #expect(EngineDiscovery.plist(forLabel: "custom", in: agents)?.resolvingSymlinksInPath().path == renamed.path)
        #expect(EngineDiscovery.plist(forLabel: "liar", in: agents) == nil)
        #expect(EngineDiscovery.plist(forLabel: "custom", in: sandbox("nowhere")) == nil)
    }

    @Test func followsHomebrewsLinkToTheActualProgram() throws {
        let program = try sandbox.write("", to: "Cellar/syncthing/2.2.0/bin/syncthing")
        try FileManager.default.createDirectory(at: sandbox("opt"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: sandbox("opt/syncthing").path, withDestinationPath: "../Cellar/syncthing/2.2.0")
        try sandbox.writeAgent("sh.brew.syncthing", arguments: [sandbox("opt/syncthing/bin/syncthing").path, "--no-browser"], fileName: "renamed")
        try sandbox.writeAgent("uninstalled", arguments: ["/nowhere/bin/syncthing"])
        try sandbox.writeAgent("bare", arguments: ["syncthing"])
        #expect(EngineDiscovery.program(forLabel: "sh.brew.syncthing", in: agents)?.path == program.resolvingSymlinksInPath().path)
        #expect(EngineDiscovery.program(forLabel: "uninstalled", in: agents)?.path == "/nowhere/bin/syncthing")
        #expect(EngineDiscovery.program(forLabel: "bare", in: agents) == nil)
        #expect(EngineDiscovery.program(forLabel: "unknown", in: agents) == nil)
    }
}

/// With a daemon that somebody else started.
@Suite(.enabled(if: Official.binary != nil)) struct RunningEngineTests {
    private let sandbox: Sandbox
    init() throws { sandbox = try Sandbox() }

    @Test func seesARunningSyncthing() async throws {
        let node = try PlainNode(home: sandbox("home"))
        defer { node.stop() }
        try await node.waitUntilItAnswers()

        let agents = sandbox("LaunchAgents")
        let found = await EngineDiscovery.existingEngine(ownLabel: "own", home: sandbox("home"), agentsDirectory: agents, launchd: FakeLaunchd().launchd)
        #expect(found == ExistingEngine(home: sandbox("home"), version: "v2.2.0", isRunning: true, manager: .unknown))

        // Our own agent is set up, but it is not the one that is running.
        try sandbox.writeAgent("own", arguments: ["/Users/sam/syncthing", "--home=\(sandbox("home").path)"])
        let intruder = await EngineDiscovery.existingEngine(ownLabel: "own", home: sandbox("home"), agentsDirectory: agents, launchd: FakeLaunchd(label: "own").launchd)
        #expect(intruder?.isRunning == true && intruder?.manager == .unknown)
    }

    @Test func respectsTheLockOfARunningSyncthing() async throws {
        let home = sandbox("home")
        #expect(!HomeLock.isHeld(in: home), "no home, no lock")
        let node = try PlainNode(home: home)
        defer { node.stop() }
        try await node.waitUntilItAnswers()
        #expect(HomeLock.isHeld(in: home))

        let launchd = FakeLaunchd()
        try sandbox.writeAgent(launchd.label)
        let manager = EngineManager(paths: sandbox.paths(label: launchd.label), launchd: launchd.launchd)
        let before = home.appending(path: "config.xml").text
        for change in [{ _ = try await manager.moveToFreePort() }, { try await manager.resetIndex() }] as [() async throws -> Void] {
            let error = await #expect(throws: EngineError.self) { try await change() }
            #expect(error?.localizedDescription.contains("Another copy of Syncthing is using it") == true)
        }
        #expect(home.appending(path: "config.xml").text == before && home.appending(path: "index-v2").exists)
        node.stop()
        #expect(!HomeLock.isHeld(in: home))
    }
}
