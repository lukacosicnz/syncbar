import EngineKit
import Foundation
import SyncthingKit

/// Whoever starts and stops the daemon. The session only ever talks to this, never to launchd, which is
/// what lets the integration tests run the same session against plain processes.
public protocol DaemonHost: Sendable {
    /// Syncthing's home, where `config.xml` says how to reach the daemon.
    var home: URL { get }
    var binary: URL { get }
    var log: URL { get }

    /// Called once when the app starts, before anything else: brings an existing installation up to date, and
    /// back to work if it was interrupted halfway through a restart.
    func prepare() async

    /// Whether our own standalone daemon is installed.
    func isInstalled() async -> Bool
    /// Someone else's setup on this Mac, if there is one.
    func existingEngine() async -> ExistingEngine?
    /// The program that runs, which is what macOS grants permissions to.
    func program(_ management: EngineInfo.Management) async -> URL?
    func status(_ management: EngineInfo.Management) async -> LaunchAgentStatus
    func start(_ management: EngineInfo.Management) async throws
    func stop(_ management: EngineInfo.Management) async throws
    func restart(_ management: EngineInfo.Management) async throws

    func install(progress: @escaping @Sendable (InstallStep) -> Void) async throws
    func installedVersion() async -> String?
    func diagnosis() async -> EngineLogDiagnosis?
    /// What is wrong with our binary, for when the daemon dies without a word: macOS kills a damaged program
    /// before it can write to its log.
    func binaryProblem() async -> String?
    func moveToFreePort() async throws -> Int
    func resetIndex() async throws
    func remove() async throws
    func logTail(lines: Int) async -> String
}
