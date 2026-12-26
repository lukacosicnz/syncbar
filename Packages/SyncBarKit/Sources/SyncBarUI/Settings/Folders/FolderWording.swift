import SwiftUI
import SyncCore
import SyncthingKit

/// What a folder is doing, in a few words.
struct FolderActivity: Equatable {
    var text: String
    var tone: StatusTone
    /// How much of the folder is in sync, while something is moving.
    var progress: Double?

    init(_ folder: Folder, in snapshot: SyncSnapshot) {
        if case .failed(let failure) = folder.state {
            self.init(failure.shortText, .critical)
        } else if folder.isPaused || folder.state == .paused {
            self.init("Paused", .neutral)
        } else if !snapshot.engine.isRunning {
            self.init(snapshot.engine.mayStillSync ? "Status unknown" : "Not syncing", .neutral)
        } else if snapshot.pause != nil {
            // What happened since the pause isn't known, so "up to date" would be a guess.
            self.init("Paused", .neutral)
        } else if let working = Self.working(folder) {
            self = working
        } else if let concern = Self.concern(folder, snapshot) {
            self.init(concern, .caution)
        } else if let paused = Self.pausedElsewhere(folder, snapshot) {
            self = paused
        } else {
            self = Self.settled(folder, snapshot)
        }
    }

    private init(_ text: String, _ tone: StatusTone, progress: Double? = nil) {
        self.text = text
        self.tone = tone
        self.progress = progress
    }

    private static func working(_ folder: Folder) -> FolderActivity? {
        switch folder.state {
        case .scanning(let progress?): .init("Checking for changes, \(Int(progress * 100))%", .active, progress: progress)
        case .scanning(nil): .init("Checking for changes", .active)
        case .preparing: .init("Preparing to sync", .active)
        case .syncing: moving(folder, "Syncing")
        case .cleaning: .init("Cleaning up old versions", .active)
        case .waiting: .init("Waiting for its turn", .active)
        default: nil
        }
    }

    private static func concern(_ folder: Folder, _ snapshot: SyncSnapshot) -> String? {
        for problem in snapshot.problems where problem.folderID == folder.id {
            switch problem {
            case .filesFailed(_, _, let count, _): return count == 1 ? "1 item can’t sync" : "\(count.formatted()) items can’t sync"
            case .unexpectedLocalChanges(_, _, let count): return count == 1 ? "1 local change" : "\(count.formatted()) local changes"
            case .unexpectedServerChanges(_, _, let count): return count == 1 ? "1 change on the server" : "\(count.formatted()) changes on the server"
            case .folderNotAccepted(_, _, _, let server): return "Not accepted by \(server)"
            case .itemsNotTaken(_, _, _, let server, let count, _, let hold) where !hold.isBusy:
                return count == 1 ? "1 item isn’t on \(server) yet" : "\(count.formatted()) items aren’t on \(server) yet"
            default: continue
            }
        }
        return nil
    }

    /// Only worth attention if something is waiting for it.
    private static func pausedElsewhere(_ folder: Folder, _ snapshot: SyncSnapshot) -> FolderActivity? {
        for case .folderPausedOnServer(folder.id, _, _, let server, let missing) in snapshot.problems { return .init("Paused on \(server)", missing > 0 ? .caution : .neutral) }
        return nil
    }

    private static func busyOnServer(_ folder: Folder, _ snapshot: SyncSnapshot) -> FolderActivity? {
        for case .itemsNotTaken(folder.id, _, _, let server, _, _, .busy(let activity)) in snapshot.problems {
            return switch activity {
            case .scanning: .init("\(server) is checking for changes", .active)
            case .cleaning: .init("\(server) is cleaning up old versions", .active)
            case .preparing: .init("\(server) is preparing to sync", .active)
            }
        }
        return nil
    }

    private static func settled(_ folder: Folder, _ snapshot: SyncSnapshot) -> FolderActivity {
        let servers = snapshot.servers.filter { folder.sharedWith.contains($0.id) }
        guard !servers.isEmpty else { return .init("Not shared with a server", .neutral) }
        guard servers.contains(where: \.isConnected) else {
            if servers.contains(where: { $0.link == .connecting }) { return .init("Connecting…", .active) }
            if servers.allSatisfy(\.isPaused) { return .init("Paused", .neutral) }
            let name = servers.count == 1 ? servers[0].name : "a server"
            let waiting = folder.outgoingItems
            guard waiting > 0 else { return .init("Waiting for \(name)", .neutral) }
            return .init(waiting == 1 ? "1 item waiting for \(name)" : "\(waiting.formatted()) items waiting for \(name)", .neutral)
        }
        if let server = servers.first(where: { folder.awaiting.contains($0.id) }) { return .init("Waiting for \(server.name)", .active) }
        if let busy = Self.busyOnServer(folder, snapshot) { return busy }
        if folder.state == .outOfDate { return .init("Waiting for a server that has the files", .neutral) }
        if folder.state == .unknown { return .init("Checking…", .neutral) }
        if folder.outgoingItems > 0 || folder.outgoingBytes > 0 { return moving(folder, "Uploading") }
        return .init("Up to date", .good)
    }

    /// The amount left rather than a percentage: the overall progress counts only the current batch, and two
    /// different percentages for the same transfer would look like a mistake.
    private static func moving(_ folder: Folder, _ verb: String) -> FolderActivity {
        guard folder.remainingBytes >= 100_000 else { return .init(verb, .active, progress: folder.completion) }
        return .init("\(verb), \(Format.bytes(folder.remainingBytes)) left", .active, progress: folder.completion)
    }
}

extension FolderFailure {
    /// Fits next to the folder's name. The full explanation is on its page.
    var shortText: String {
        switch self {
        case .missing(let volume?): "“\(volume)” isn’t connected"
        case .missing(nil): "Can’t be found"
        case .markerMissing: "Looks different than before"
        case .blockedByMacOS: "Blocked by macOS"
        case .noPermission: "No permission"
        case .diskFull: "Not enough disk space"
        case .invalidIgnorePattern: "Invalid ignore pattern"
        case .other: "Stopped"
        }
    }
}

extension Folder {
    /// As people write it: `~/Documents` rather than `/Users/sam/Documents`.
    var displayPath: String { (path as NSString).abbreviatingWithTildeInPath }

    /// `nil` when nothing is known yet, which is different from an empty folder.
    var contentsText: String? {
        guard totalFiles > 0 || totalBytes > 0 || (state == .upToDate && !isPaused) else { return nil }
        return "\(Format.bytes(totalBytes)), \(totalFiles == 1 ? "1 file" : "\(totalFiles.formatted()) files")"
    }
}

extension Folder.Direction {
    /// The ones a person can choose here. An encrypted folder is set up with a password on the other side.
    static let choices: [Folder.Direction] = [.both, .sendOnly, .receiveOnly]

    var title: LocalizedStringKey {
        switch self {
        case .both: "Send and receive"
        case .sendOnly: "Send only"
        case .receiveOnly: "Receive only"
        case .receiveEncrypted: "Receive encrypted"
        }
    }
    var explanation: LocalizedStringKey {
        switch self {
        case .both: "Changes on either side are copied to the other."
        case .sendOnly: "This Mac’s files are copied to the server. Changes made there aren’t copied back."
        case .receiveOnly: "The server’s files are copied to this Mac. Changes made here aren’t sent."
        case .receiveEncrypted: "This Mac keeps an encrypted copy that only the other side can read. Set up in Syncthing’s web interface."
        }
    }
}
