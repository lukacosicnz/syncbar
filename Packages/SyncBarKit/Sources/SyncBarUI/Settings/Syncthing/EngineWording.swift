import SwiftUI
import SyncCore

/// The daemon's state and who looks after it, in words.
struct EngineSummary {
    var text: String
    var tone: StatusTone

    init(_ phase: EnginePhase) {
        (text, tone) = switch phase {
        case .checking: ("Looking for it…", .active)
        case .notInstalled: ("Not installed", .neutral)
        case .stopped: ("Stopped", .neutral)
        case .starting: ("Starting…", .active)
        case .running: ("Running", .good)
        case .stopping: ("Stopping…", .active)
        case .failed(.notResponding): ("Not responding", .critical)
        case .failed(.accessDenied), .failed(.notSyncthing), .failed(.unreachable): ("Not connected", .critical)
        // The reason is given right below.
        case .failed: ("Not running", .critical)
        }
    }
}

extension EngineInfo {
    /// Not hearing from Syncthing doesn't mean that it has stopped.
    var mayStillSync: Bool {
        switch phase {
        case .failed(.accessDenied), .failed(.notResponding), .failed(.notSyncthing), .failed(.unreachable), .failed(.lockedByAnotherInstance), .failed(.other): true
        default: false
        }
    }

    var managerName: String {
        switch management {
        case .standalone: "SyncBar"
        case .launchAgent(let label): isFromHomebrew ? "Homebrew" : label
        case .external: "Another program"
        }
    }

    var managerExplanation: LocalizedStringKey {
        switch management {
        case .standalone: "It’s a separate program that starts when you log in and keeps running when SyncBar is quit."
        case .launchAgent: isFromHomebrew ? "SyncBar can start and stop it. Homebrew installs its updates." : "It was set up as a background item before SyncBar. SyncBar can start and stop it."
        case .external: "It was already running. SyncBar can show and change its settings, but not start or stop it."
        }
    }
}
