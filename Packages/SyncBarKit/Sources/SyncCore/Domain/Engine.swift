import EngineKit
import Foundation
import SyncthingKit

/// The state of the Syncthing daemon as seen from this app. The daemon runs on its own under launchd;
/// these phases are observations, not something the app owns.
public enum EnginePhase: Sendable, Equatable {
    /// The app has just launched and hasn't looked yet.
    case checking
    case notInstalled
    case stopped
    case starting
    case running
    case stopping
    case failed(EngineFailure)
}

public enum EngineFailure: Sendable, Equatable {
    /// Switched off by the user under System Settings › General › Login Items & Extensions.
    case blockedInSystemSettings
    case portInUse(Int)
    case lockedByAnotherInstance
    case configurationInvalid(String)
    /// The config was written by a newer Syncthing than the one installed.
    case configurationTooNew
    case keepsCrashing(lastLine: String?)
    case binaryDamaged(String)
    case accessDenied
    /// The process is alive but its API has stopped answering.
    case notResponding
    case notSyncthing
    /// The instance the user entered an address for doesn't answer.
    case unreachable(String)
    case other(String)
}

public struct EngineInfo: Sendable, Equatable {
    public enum Management: Sendable, Equatable {
        /// Installed by this app as a launch agent. Runs whether or not the app does.
        case standalone
        /// Someone else's launch agent, e.g. Homebrew's. Can be started and stopped, not updated.
        case launchAgent(label: String)
        /// Found running, started by something this app doesn't control.
        case external
    }

    public var phase: EnginePhase = .checking
    public var management: Management = .standalone
    public var version: String?
    public var startedAt: Date?
    public var memory: Int64?
    public var webInterface: URL?
    public var home: URL?
    public var binary: URL?
    public var logFile: URL?
    public var update: EngineUpdate = .unknown

    public init() {}
    public var isRunning: Bool { phase == .running }
    public var canStartAndStop: Bool { management != .external }
    public var isFromHomebrew: Bool { if case .launchAgent(let label) = management { EngineDiscovery.isFromHomebrew(label: label) } else { false } }
}

public enum EngineUpdate: Sendable, Equatable {
    case unknown
    case upToDate(checkedAt: Date)
    case available(version: String)
    case installing(version: String)
    /// Builds from a package manager update themselves elsewhere.
    case managedElsewhere
}

/// Daemon-wide options the settings window exposes.
public struct EngineOptions: Sendable, Equatable {
    public var globalDiscovery = true
    public var localDiscovery = true
    public var relays = true
    public var natTraversal = true
    public var listenAddresses = ["default"]
    public var automaticUpdates = true
    public var usageReporting = false
    public var crashReporting = true
    /// KiB/s, 0 = unlimited.
    public var limits = SpeedLimits()

    public init() {}
}

public struct SpeedLimits: Sendable, Equatable, Codable {
    /// KiB/s, 0 = unlimited.
    public var download = 0
    public var upload = 0
    /// Also apply to devices on the local network.
    public var includeLocalNetwork = false

    public init(download: Int = 0, upload: Int = 0, includeLocalNetwork: Bool = false) {
        self.download = download
        self.upload = upload
        self.includeLocalNetwork = includeLocalNetwork
    }
    public var isUnlimited: Bool { download == 0 && upload == 0 }
}
