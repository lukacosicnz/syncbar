import Foundation
import SyncthingKit

// The public surface of EngineKit. SyncCore and the setup UI are written against these types.

/// Every location the daemon uses. The daemon must keep working if the app is quit, moved or deleted,
/// so nothing here points into the app bundle.
public struct EnginePaths: Sendable, Equatable {
    /// launchd label of the agent, e.g. `com.example.syncbar.syncthing`.
    public var label: String
    /// Syncthing's own home (config, keys, database). The standard location, so any other Syncthing
    /// tool finds the same setup.
    public var home: URL
    public var binary: URL
    public var agentPlist: URL
    public var log: URL

    public init(label: String, home: URL, binary: URL, agentPlist: URL, log: URL) {
        self.label = label
        self.home = home
        self.binary = binary
        self.agentPlist = agentPlist
        self.log = log
    }

    public static func standard(label: String) -> EnginePaths {
        let library = URL.libraryDirectory
        return EnginePaths(
            label: label,
            home: SyncthingConfigFile.defaultHome,
            binary: library.appending(path: "Application Support/SyncBar/Engine/syncthing"),
            agentPlist: library.appending(path: "LaunchAgents/\(label).plist"),
            log: library.appending(path: "Logs/SyncBar/syncthing.log"))
    }
}

/// What launchd knows about an agent.
public enum LaunchAgentStatus: Sendable, Equatable {
    /// No plist on disk.
    case notInstalled
    /// Switched off by the user in System Settings › Login Items & Extensions.
    case blocked
    /// The plist exists but isn't loaded: stopped on purpose.
    case notLoaded
    /// Loaded but not running, having exited cleanly.
    case idle
    case running(pid: Int32)
    /// launchd keeps restarting it: it exits with an error soon after every start.
    case failing(exitCode: Int?)
}

public enum InstallStep: Sendable, Equatable {
    case lookingUpRelease
    case downloading(received: Int64, total: Int64)
    case verifying
    case installing
    case starting
}

public struct EngineRelease: Sendable, Equatable {
    public var version: String
    public var url: URL
    public var size: Int64
    /// Lowercase hex.
    public var sha256: String
    public init(version: String, url: URL, size: Int64, sha256: String) {
        self.version = version
        self.url = url
        self.size = size
        self.sha256 = sha256
    }
}

public enum EngineError: Error, Sendable, Equatable {
    case offline
    case downloadFailed(String)
    case checksumMismatch
    /// The binary isn't signed by the Syncthing project.
    case untrustedSignature(String)
    case notWritable(path: String)
    case blockedInSystemSettings
    case launchFailed(String)
    case didNotStop
    case configurationFailed(String)
}

/// A Syncthing setup that already exists on this Mac.
public struct ExistingEngine: Sendable, Equatable {
    public enum Manager: Sendable, Equatable {
        /// `launchctl` label plus a name people recognise ("Homebrew", or the label itself).
        case launchAgent(label: String, name: String)
        case unknown
    }
    public var home: URL
    public var version: String?
    public var isRunning: Bool
    public var manager: Manager
    public init(home: URL, version: String?, isRunning: Bool, manager: Manager) {
        self.home = home
        self.version = version
        self.isRunning = isRunning
        self.manager = manager
    }
}

/// Why the daemon keeps failing, read from the end of its log.
public enum EngineLogDiagnosis: Sendable, Equatable {
    case portInUse(Int)
    case lockedByAnotherInstance
    case configurationInvalid(String)
    case configurationTooNew
    case other(String)
}
