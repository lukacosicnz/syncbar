import EngineKit
import Foundation

/// The daemon as launchd runs it: the one this app installed, or one that was on this Mac before.
public struct LaunchdHost: DaemonHost {
    private let manager: EngineManager

    public init(paths: EnginePaths) { manager = EngineManager(paths: paths) }

    public func prepare() async {
        guard manager.isInstalled else { return }
        // An update of this app may bring a better launch agent. The daemon uses it from its next start on.
        _ = try? manager.refreshPlist()
        _ = try? await manager.agent.resumeIfInterrupted()
    }

    public var home: URL { manager.paths.home }
    public var binary: URL { manager.paths.binary }
    public var log: URL { manager.paths.log }

    public func isInstalled() -> Bool { manager.isInstalled }
    public func existingEngine() async -> ExistingEngine? { await EngineDiscovery.existingEngine(ownLabel: manager.paths.label, home: home) }

    public func program(_ management: EngineInfo.Management) -> URL? {
        switch management {
        case .standalone: binary
        case .launchAgent(let label): EngineDiscovery.program(forLabel: label)
        case .external: nil
        }
    }
    public func status(_ management: EngineInfo.Management) async -> LaunchAgentStatus { await agent(management)?.status() ?? .notInstalled }
    public func start(_ management: EngineInfo.Management) async throws { try await requireAgent(management).start() }
    public func stop(_ management: EngineInfo.Management) async throws { try await requireAgent(management).stop() }
    public func restart(_ management: EngineInfo.Management) async throws { try await requireAgent(management).restart() }

    public func install(progress: @escaping @Sendable (InstallStep) -> Void) async throws { try await manager.install(progress: progress) }
    public func installedVersion() async -> String? { manager.isInstalled ? await manager.binaryVersion() : nil }
    public func diagnosis() -> EngineLogDiagnosis? { manager.diagnosis() }
    public func binaryProblem() -> String? {
        do {
            try manager.verifyBinary()
            return nil
        } catch { return error.localizedDescription }
    }
    public func moveToFreePort() async throws -> Int { try await manager.moveToFreePort() }
    public func resetIndex() async throws { try await manager.resetIndex() }
    public func remove() async throws { try await manager.remove() }
    public func logTail(lines: Int) -> String { manager.logTail(lines: lines) }

    private func agent(_ management: EngineInfo.Management) -> LaunchAgent? {
        switch management {
        case .standalone: manager.agent
        case .launchAgent(let label): EngineDiscovery.plist(forLabel: label).map { LaunchAgent(label: label, plist: $0) }
        case .external: nil
        }
    }

    private func requireAgent(_ management: EngineInfo.Management) throws -> LaunchAgent {
        guard let agent = agent(management) else { throw ActionError("The launch agent that runs Syncthing is gone.") }
        return agent
    }
}
