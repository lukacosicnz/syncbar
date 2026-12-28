import Foundation
import SyncthingKit

public struct PauseState: Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        case user
        case battery
        case lowPowerMode
        case hotspot
        case lowDataMode
    }
    public var reason: Reason
    public var until: Date?
    public init(reason: Reason, until: Date? = nil) {
        self.reason = reason
        self.until = until
    }
}

/// The one-line answer to "is everything OK?".
public enum OverallStatus: Sendable, Equatable {
    public enum SetupStep: Sendable, Equatable { case engine, server, folder }

    case checking
    case setUp(SetupStep)
    case stopped
    case starting
    case stopping
    case engineFailed(EngineFailure)
    case paused(PauseState)
    case attention(count: Int)
    case macOffline
    case serverOffline
    case waitingForApproval
    case connecting
    case scanning
    case syncing
    case upToDate
}

public enum StatusTone: Sendable, Equatable { case good, active, neutral, caution, critical }

/// Everything the interface shows, as one immutable value. The live session publishes a new one
/// whenever something changes; previews and tests build them by hand.
public struct SyncSnapshot: Sendable, Equatable {
    public var status: OverallStatus = .checking
    public var engine = EngineInfo()
    public var options: EngineOptions?
    public var thisDevice: ThisDevice?
    public var servers: [Server] = []
    public var folders: [Folder] = []
    public var gitHandoffs: [GitHandoffStatus] = []
    public var gitAutomation: [String: GitHandoffAutomation] = [:]
    public var transfer = TransferSummary()
    public var pause: PauseState?
    public var isMacOffline = false
    /// Most severe first.
    public var problems: [Problem] = []
    public var requests: [IncomingRequest] = []
    /// Folders that servers still offer although they were removed or dismissed here.
    public var dismissedFolders: [IncomingRequest] = []
    /// Where removed folders were, by their ID.
    public var formerFolders: [String: String] = [:]
    /// Newest first.
    public var activity: [ActivityItem] = []
    public var trafficToday = TrafficDay(day: "", download: 0, upload: 0)
    public var isSlowModeActive = false
    /// A folder's first encrypted copy gets the same password as those of other folders.
    public var reusesPassword = false

    public init() {}

    public var totalBytes: Int64 { folders.reduce(0) { $0 + $1.totalBytes } }
    public var formerFolderPaths: [String] { formerFolders.values.sorted() }
    public func folder(_ id: String) -> Folder? { folders.first { $0.id == id } }
    public func server(_ id: DeviceID) -> Server? { servers.first { $0.id == id } }

    /// Problems worth interrupting for. Informational ones stay next to the thing they describe.
    public var importantProblems: [Problem] { problems.filter { $0.severity >= .warning } }
}

// MARK: - Resolution

extension SyncSnapshot {
    /// Reduces the snapshot to a single status. The order of the checks is the whole point: a stopped
    /// daemon explains a disconnected server, a pause explains missing progress, and so on.
    public func resolvedStatus() -> OverallStatus {
        switch engine.phase {
        case .checking: return .checking
        case .notInstalled: return .setUp(.engine)
        case .stopped: return .stopped
        case .starting: return .starting
        case .stopping: return .stopping
        case .failed(let failure): return .engineFailed(failure)
        case .running: break
        }

        if servers.isEmpty { return .setUp(.server) }
        if folders.isEmpty { return .setUp(.folder) }
        // While somebody has resumed one of the servers, it isn't true anymore that everything is paused.
        if servers.allSatisfy(\.isPaused) { return .paused(pause ?? PauseState(reason: .user)) }
        if folders.allSatisfy(\.isPaused) { return .paused(PauseState(reason: .user)) }

        let active = servers.filter { !$0.isPaused }
        let isConnected = active.contains(where: \.isConnected)
        if isConnected, transfer.isActive, !transfer.isStalled { return .syncing }

        if problems.contains(where: { $0.severity == .critical }) { return .attention(count: importantProblems.count) }

        if !isConnected {
            if isMacOffline { return .macOffline }
            if active.contains(where: { $0.link == .connecting || $0.link == .offline(.staleConnection) }) { return .connecting }
            if active.contains(where: { $0.link == .offline(.notAccepted) }) { return .waitingForApproval }
            return .serverOffline
        }

        if !importantProblems.isEmpty { return .attention(count: importantProblems.count) }
        // Some server is there, but the files are on another. One that was paused on purpose isn't missed.
        let missing = Set(active.filter { !$0.isConnected }.map(\.id))
        if folders.contains(where: { $0.state == .outOfDate && !missing.isDisjoint(with: $0.sharedWith) }) { return .serverOffline }

        let isScanning = folders.contains { folder in
            switch folder.state {
            case .scanning, .preparing, .waiting, .cleaning, .syncing, .unknown: true
            default: !folder.awaiting.isEmpty
            }
        }
        let isRemoteBusy = problems.contains {
            if case .itemsNotTaken(_, _, _, _, _, _, .busy) = $0 { true } else { false }
        }
        return isScanning || isRemoteBusy ? .scanning : .upToDate
    }
}

// MARK: - Wording

extension SyncSnapshot {
    public var tone: StatusTone {
        switch status {
        case .upToDate: .good
        case .syncing, .scanning, .connecting, .starting: .active
        case .checking, .stopping, .stopped, .paused, .setUp, .macOffline, .serverOffline: .neutral
        case .attention: problems.first?.severity == .critical ? .critical : .caution
        case .waitingForApproval: .caution
        case .engineFailed: .critical
        }
    }

    private var missingServers: [Server] { servers.filter { !$0.isPaused && !$0.isConnected } }
    private var serverName: String { missingServers.count == 1 ? missingServers[0].name : servers.count == 1 ? servers[0].name : "your servers" }
    /// Whose turn it is during a transfer.
    private var partnerName: String {
        let receiving = transfer.downloadRemaining > 0 ? [] : servers.filter { $0.isConnected && $0.pendingItems > 0 }
        let partners = receiving.isEmpty ? servers.filter(\.isConnected) : receiving
        return partners.count == 1 ? partners[0].name : "your servers"
    }

    public var headline: String {
        switch status {
        case .checking: return "Checking…"
        case .setUp(.engine): return "Finish setting up"
        case .setUp(.server): return "Add your server"
        case .setUp(.folder): return "Choose a folder to sync"
        case .stopped: return "Stopped"
        case .starting: return "Starting…"
        case .stopping: return "Stopping…"
        case .engineFailed(let failure): return failure.headline
        case .paused(let pause):
            switch pause.reason {
            case .user: return "Paused"
            case .battery: return "Paused on battery"
            case .lowPowerMode: return "Paused in Low Power Mode"
            case .hotspot: return "Paused on hotspot"
            case .lowDataMode: return "Paused in Low Data Mode"
            }
        case .attention(let count): return count == 1 ? "Needs your attention" : "\(count) things need attention"
        case .macOffline: return "You’re offline"
        case .serverOffline: return missingServers.count == 1 ? "\(serverName) is offline" : "Servers are offline"
        case .waitingForApproval: return "Waiting for approval"
        case .connecting: return "Connecting…"
        case .scanning: return "Checking for changes"
        case .syncing:
            // A rounded 100 % would claim to be done while data is still moving.
            guard let progress = transfer.progress else { return "Syncing" }
            return "Syncing \(min(99, Int(progress * 100)))%"
        case .upToDate: return "Up to date"
        }
    }

    /// When this has to wrap, it does so between the facts and not inside "14.2 MB".
    private static func joined(_ facts: [String]) -> String { facts.map { $0.replacing(" ", with: "\u{A0}") }.joined(separator: " · ") }

    public func detail(now: Date = .now) -> String {
        switch status {
        case .checking: return "Looking for Syncthing"
        case .setUp(.engine): return "Syncthing isn’t installed yet"
        case .setUp(.server): return "Connect a server to start syncing"
        case .setUp(.folder): return servers.contains(where: \.isConnected) ? "Connected to \(servers.first(where: \.isConnected)?.name ?? "your server")" : "Pick what should be on both sides"
        case .stopped: return "Syncthing isn’t running"
        case .starting: return "Syncthing is starting up"
        case .stopping: return "Syncthing is shutting down"
        case .engineFailed(let failure): return failure.explanation
        case .paused(let pause):
            switch pause.reason {
            case .user: return pause.until.map { "Resumes \(Format.clock($0, now: now))" } ?? "Nothing syncs until you resume"
            case .battery: return "Resumes when you connect power"
            case .lowPowerMode: return "Resumes when Low Power Mode is off"
            case .hotspot: return "Resumes on a regular network"
            case .lowDataMode: return "Resumes on a network without Low Data Mode"
            }
        case .attention: return importantProblems.first?.title ?? "See below"
        case .macOffline: return "Syncing continues when you’re back online"
        case .serverOffline:
            let pending = max(missingServers.map(\.pendingBytes).max() ?? 0, folders.reduce(0) { $1.state == .outOfDate ? $0 + $1.neededBytes : $0 })
            let seen = missingServers.compactMap(\.lastSeen).max().map { "Last seen \(Format.ago($0, now: now))" } ?? "Not seen yet"
            return Self.joined(pending > 0 ? [seen, "\(Format.bytes(pending)) waiting"] : [seen])
        case .waitingForApproval: return "Add this Mac’s device ID on \(serverName)"
        case .connecting: return "Reaching \(serverName)"
        case .scanning:
            let scanning = folders.first { if case .scanning = $0.state { true } else { false } }
            if let scanning, case .scanning(let progress?) = scanning.state { return "\(scanning.name) · \(Int(progress * 100))%" }
            if let scanning { return scanning.name }
            if let remote = problems.first(where: { if case .itemsNotTaken(_, _, _, _, _, _, .busy) = $0 { true } else { false } }),
               case .itemsNotTaken(_, let name, _, let server, _, _, .busy(let activity)) = remote {
                return switch activity {
                case .scanning: "\(server) is checking “\(name)”"
                case .cleaning: "\(server) is cleaning up “\(name)”"
                case .preparing: "\(server) is preparing “\(name)”"
                }
            }
            return servers.first { server in folders.contains { $0.awaiting.contains(server.id) } }.map { "Waiting for \($0.name)" } ?? "This won’t take long"
        case .syncing:
            let items = transfer.itemsRemaining
            // Small amounts are gone before anyone could follow the number.
            let left = transfer.bytesRemaining >= 100_000 || items == 0 ? Format.bytes(transfer.bytesRemaining) : items == 1 ? "1 item" : "\(items.formatted()) items"
            if transfer.isWaiting { return Self.joined(["Waiting for \(partnerName)", "\(left) left"]) }
            return Self.joined(["\(left) left"] + (transfer.timeRemaining.map { [Format.remaining($0)] } ?? []))
        case .upToDate:
            // With those that are there, that is.
            let missing = servers.filter { if case .offline = $0.link { true } else { false } }
            if let first = missing.first {
                let pending = missing.map(\.pendingBytes).max() ?? 0
                return Self.joined([missing.count == 1 ? "\(first.name) is offline" : "\(missing.count) servers are offline"] + (pending > 0 ? ["\(Format.bytes(pending)) waiting"] : []))
            }
            return "\(Format.bytes(totalBytes)) in \(folders.count == 1 ? "1 folder" : "\(folders.count) folders")"
        }
    }
}

extension EngineFailure {
    public var headline: String {
        switch self {
        case .blockedInSystemSettings: "Syncthing is switched off"
        case .accessDenied, .notSyncthing, .notResponding: "Can’t talk to Syncthing"
        case .unreachable: "Can’t reach Syncthing"
        case .binaryDamaged: "Syncthing is damaged"
        default: "Syncthing can’t start"
        }
    }

    public var explanation: String {
        switch self {
        case .blockedInSystemSettings: "Allow it under System Settings › General › Login Items & Extensions"
        case .portInUse(let port): "Another program is using port \(String(port))"
        case .lockedByAnotherInstance: "Another copy of Syncthing is using the same settings"
        case .configurationInvalid: "Its configuration file is damaged"
        case .configurationTooNew: "Its settings were saved by a newer version. Update Syncthing"
        case .keepsCrashing(let line): line ?? "It quits right after starting. The log may say why"
        case .binaryDamaged(let reason): reason
        case .accessDenied: "The API key was refused"
        case .notResponding: "It’s running but doesn’t answer"
        case .notSyncthing: "Another program answers at its address"
        case .unreachable(let address): "Nothing answers at \(address)"
        case .other(let message): message
        }
    }

    /// The explanation as a complete sentence, for places with room for one.
    public var sentence: String {
        guard let last = explanation.last, !".!?…”".contains(last) else { return explanation }
        return explanation + "."
    }
}
