import Foundation
import SyncthingKit

/// Finds a Syncthing that was here before this app, so that it can be used instead of fought with.
public enum EngineDiscovery {
    /// Where the launch agents of the logged in user live.
    public static let agentsDirectory = URL.libraryDirectory.appending(path: "LaunchAgents", directoryHint: .isDirectory)

    /// Another Syncthing that is already set up on this Mac, who runs it, and whether it runs.
    ///
    /// `ownLabel` is our agent, which doesn't count. `nil` when there is no setup at all, or only our own.
    /// The result's `home` differs from `home` when a launch agent runs Syncthing with a home of its own.
    public static func existingEngine(ownLabel: String, home: URL = SyncthingConfigFile.defaultHome,
                                      agentsDirectory: URL = EngineDiscovery.agentsDirectory) async -> ExistingEngine? {
        await existingEngine(ownLabel: ownLabel, home: home, agentsDirectory: agentsDirectory, launchd: Launchd())
    }

    static func existingEngine(ownLabel: String, home: URL, agentsDirectory: URL, launchd: Launchd) async -> ExistingEngine? {
        let agents = AgentFile.all(in: agentsDirectory).filter(\.runsSyncthing)
        let configured = agents.filter { $0.label != ownLabel && isConfigured($0.syncthingHome ?? home) }
        // Prefer whoever runs the standard home over someone's side project.
        let other = configured.first { $0.usesHome(home) } ?? configured.first
        let itsHome = other?.syncthingHome ?? home
        guard isConfigured(itsHome) else { return nil }

        let ownAgent = agents.first { $0.label == ownLabel }
        var isOurs = false
        if let ownAgent, (ownAgent.syncthingHome ?? home).isSameFolder(as: itsHome),
           case .running = await LaunchAgent(label: ownLabel, plist: ownAgent.url, log: nil, launchd: launchd).status() {
            isOurs = true // Only one Syncthing at a time can have a home, so whoever answers there is ours.
        }
        let running = isOurs ? nil : await runningEngine(in: itsHome)
        if let other {
            return ExistingEngine(home: itsHome, version: running?.version, isRunning: running != nil,
                                  manager: .launchAgent(label: other.label, name: other.managerName))
        }
        if ownAgent != nil, running == nil { return nil }
        return ExistingEngine(home: itsHome, version: running?.version, isRunning: running != nil, manager: .unknown)
    }

    /// Homebrew changed its labels: `homebrew.mxcl.syncthing` became `sh.brew.syncthing`. Both are out there.
    public static func isFromHomebrew(label: String) -> Bool { label.hasPrefix("homebrew.mxcl.") || label.hasPrefix("sh.brew.") }

    /// The plist of a launch agent by label, for controlling e.g. Homebrew's Syncthing.
    public static func plist(forLabel label: String, in agentsDirectory: URL = EngineDiscovery.agentsDirectory) -> URL? {
        agent(forLabel: label, in: agentsDirectory)?.url
    }

    /// The program a launch agent runs, with links resolved: the file that needs Full Disk Access.
    ///
    /// Homebrew's plist names a link that stays the same across updates. macOS gives its permissions to the file
    /// behind it, so that is the one people have to pick. After an update by Homebrew it is a different one.
    public static func program(forLabel label: String, in agentsDirectory: URL = EngineDiscovery.agentsDirectory) -> URL? {
        // launchd would look for a bare name in a few system folders. Nobody installs Syncthing there.
        guard let program = agent(forLabel: label, in: agentsDirectory)?.program, program.hasPrefix("/") else { return nil }
        return URL(filePath: program).resolvingSymlinksInPath()
    }

    private static func agent(forLabel label: String, in agentsDirectory: URL) -> AgentFile? {
        // The file is nearly always named after the label, but nothing enforces it.
        if let expected = AgentFile(agentsDirectory.appending(path: "\(label).plist")), expected.label == label { return expected }
        return AgentFile.all(in: agentsDirectory).first { $0.label == label }
    }

    private static func isConfigured(_ home: URL) -> Bool { SafeFile.exists(SyncthingConfigFile.url(inHome: home)) }

    private struct RunningEngine {
        /// `nil` when somebody is certainly there but can't say.
        var version: String?
    }

    private static func runningEngine(in home: URL) async -> RunningEngine? {
        if let endpoint = try? SyncthingConfigFile(home: home).endpoint {
            do {
                return RunningEngine(version: try await SyncthingClient(endpoint: endpoint).identify().version)
            } catch {
                if error == .migratingDatabase { return RunningEngine() }
            }
        }
        // The web interface can be turned off or busy. The lock on the home can't.
        return HomeLock.isHeld(in: home) ? RunningEngine() : nil
    }
}

extension AgentFile {
    /// Includes the "Syncthing" inside Syncthing.app.
    var runsSyncthing: Bool { (program as NSString).lastPathComponent.lowercased() == "syncthing" }

    /// The home passed on the command line or through the environment. `nil` means Syncthing's default.
    var syncthingHome: URL? {
        for (index, argument) in arguments.enumerated() {
            for option in ["--home", "-home", "-H", "--config", "-config", "-C"] {
                if argument == option, index + 1 < arguments.count { return URL(filePath: arguments[index + 1], directoryHint: .isDirectory) }
                if argument.hasPrefix(option + "=") { return URL(filePath: String(argument.dropFirst(option.count + 1)), directoryHint: .isDirectory) }
            }
        }
        return (environment["STHOMEDIR"] ?? environment["STCONFDIR"]).map { URL(filePath: $0, directoryHint: .isDirectory) }
    }

    func usesHome(_ home: URL) -> Bool { syncthingHome?.isSameFolder(as: home) ?? true }

    /// A name people recognize, or else the label.
    var managerName: String {
        if EngineDiscovery.isFromHomebrew(label: label) { return "Homebrew" }
        if label.contains("github.syncthing") || label.contains("syncthing-macosx") || program.contains("/Syncthing.app/") { return "Syncthing for macOS" }
        return label
    }
}

private extension URL {
    func isSameFolder(as other: URL) -> Bool { resolvingSymlinksInPath().standardizedFileURL.path == other.resolvingSymlinksInPath().standardizedFileURL.path }
}
