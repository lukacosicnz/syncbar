import Foundation
import ServiceManagement

/// Everything `LaunchAgent` needs from the system, so its decisions can be tested without touching launchd.
struct Launchd: Sendable {
    var run: CommandRunner = { await Command.run($0) }
    /// Whether the user switched an agent off under System Settings › General › Login Items & Extensions.
    var isBlocked: @Sendable (URL) -> Bool = { Self.isSwitchedOff($0) }
    /// How long a process has been running.
    var age: @Sendable (pid_t) -> TimeInterval? = { Self.age(of: $0) }
    /// Waits, even in a canceled task. `Task.sleep` would return at once there and turn every wait for
    /// launchd into a race that launchd loses.
    var pause: @Sendable (TimeInterval) async -> Void = { seconds in
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { continuation.resume() }
        }
    }

    /// `launchctl` exits with this when the domain has no such job.
    static let unknownJob: Int32 = 113
    /// The least time between two starts of a job (`ThrottleInterval`). launchd makes earlier ones wait.
    static let throttleInterval: TimeInterval = 10

    func launchctl(_ arguments: String..., timeout: TimeInterval = 30) async -> Command.Output {
        await run(Command(program: "/bin/launchctl", arguments: arguments, timeout: timeout))
    }

    /// Nothing but this tells: for a switched off agent `launchctl bootstrap` reports success, launchd drops
    /// the job a moment later, and `launchctl print-disabled` doesn't mention it.
    private static func isSwitchedOff(_ plist: URL) -> Bool {
        // Only agents in the user's own folder are listed there. The answer for any other path means nothing.
        guard plist.deletingLastPathComponent().standardizedFileURL.path == EngineDiscovery.agentsDirectory.standardizedFileURL.path else { return false }
        return SMAppService.statusForLegacyPlist(at: plist) == .requiresApproval
    }

    private static func age(of pid: pid_t) -> TimeInterval? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date.now.timeIntervalSince1970 - TimeInterval(info.pbi_start_tvsec) - TimeInterval(info.pbi_start_tvusec) / 1_000_000
    }
}
