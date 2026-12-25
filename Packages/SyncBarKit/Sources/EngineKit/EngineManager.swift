import Foundation
import SyncthingKit

/// Our own Syncthing: the official binary, run by launchd as an agent of the logged in user.
///
/// Installation, updates and repairs happen here. Keeping it running doesn't: that is launchd's job, which it
/// does the same whether the app is open, closed or in the Trash.
public struct EngineManager: Sendable {
    public let paths: EnginePaths
    let launchd: Launchd
    let releaseFeed: String

    public init(paths: EnginePaths) { self.init(paths: paths, launchd: Launchd()) }

    init(paths: EnginePaths, launchd: Launchd, releaseFeed: String = ReleaseFeed.address) {
        self.paths = paths
        self.launchd = launchd
        self.releaseFeed = releaseFeed
    }

    public var agent: LaunchAgent { LaunchAgent(label: paths.label, plist: paths.agentPlist, log: log, launchd: launchd) }
    var log: EngineLog { EngineLog(url: paths.log) }

    /// Whether binary and launch agent are both in place. Says nothing about whether it runs.
    public var isInstalled: Bool { hasBinary && SafeFile.exists(paths.agentPlist) }
    var hasBinary: Bool { FileManager.default.isExecutableFile(atPath: paths.binary.path) }

    // MARK: Looking after the installation

    /// Makes sure the plist on disk is the one this app version wants. Returns true if it changed; the daemon
    /// uses the new one from its next `restart()` or login on.
    ///
    /// Without a binary there is nothing to run and this does nothing, so that it can be called at every launch.
    @discardableResult
    public func refreshPlist() throws(EngineError) -> Bool {
        guard hasBinary else { return false }
        return try AgentPlist(paths).write(to: paths.agentPlist)
    }

    /// Throws `.untrustedSignature` unless the binary is an intact official build. Worth calling when the daemon
    /// keeps failing without a `diagnosis()`: macOS kills a damaged program before it can write to its log.
    public func verifyBinary() throws(EngineError) { try BinarySignature.verify(paths.binary) }

    /// The version of the binary on disk, such as `v2.2.0`. While an update waits for its restart, the running
    /// daemon is still the older one.
    public func binaryVersion() async -> String? { await Self.version(of: paths.binary) }

    static func version(of binary: URL) async -> String? {
        let result = await Command.run(Command(program: binary.path, arguments: ["--version"]))
        // syncthing v2.2.0 "Hafnium Hornet" (go1.27.4 darwin-arm64) builder@github.syncthing.net …
        guard result.succeeded, let match = result.text.firstMatch(of: /^syncthing (v\S+)/) else { return nil }
        return String(match.1)
    }

    // MARK: Log

    public func logTail(lines: Int) -> String { log.tail(lines: lines) }

    /// Why the latest start failed. `nil` when it looks fine, and also when the log has nothing to say about it.
    public func diagnosis() -> EngineLogDiagnosis? {
        let limit = 200_000
        return EngineLogDiagnosis(log: log.tail(bytes: limit), isCut: log.size > limit)
    }
}
