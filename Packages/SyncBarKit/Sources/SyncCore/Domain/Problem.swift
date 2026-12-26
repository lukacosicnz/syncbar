import Foundation
import SyncthingKit

/// What a server itself says about a folder it hasn't taken items for.
public enum RemoteHold: Sendable, Equatable {
    /// What the server is doing with the folder instead of taking new items.
    public enum Activity: String, Sendable, Equatable {
        case scanning, cleaning, preparing
    }

    /// We couldn't ask (no SSH login or unreachable), or the server reports neither activity nor errors.
    case unknown
    /// The server is busy with the folder itself: scanning, cleaning up or preparing to sync.
    case busy(Activity)
    /// The server reports errors on the folder or its files.
    case failed(reasons: [String], causes: [FailedItem.Cause])

    public var isBusy: Bool {
        if case .busy = self { true } else { false }
    }
}

/// Something the user may want to act on. Problems carry facts; the wording and the fixes on offer are
/// derived from them in one place, so the panel, the menu, notifications and VoiceOver always agree.
public enum Problem: Sendable, Equatable, Identifiable {
    case folderFailed(id: String, name: String, path: String, FolderFailure)
    case filesFailed(folderID: String, name: String, count: Int, sample: String?)
    case unexpectedLocalChanges(folderID: String, name: String, count: Int)
    /// A send-only folder was changed on the server.
    case unexpectedServerChanges(folderID: String, name: String, count: Int)
    case folderNotShared(id: String, name: String)
    case folderNotAccepted(folderID: String, name: String, serverID: DeviceID, serverName: String)
    /// `missing` is how many items it doesn't have because of that.
    case folderPausedOnServer(folderID: String, name: String, serverID: DeviceID, serverName: String, missing: Int)
    case serverUnreachable(DeviceID, name: String, OfflineReason, lastSeen: Date?)
    case serverUsesRelay(DeviceID, name: String)
    /// The server is connected but leaves things it needs.
    case itemsNotTaken(folderID: String, name: String, serverID: DeviceID, serverName: String, count: Int, isEncrypted: Bool, hold: RemoteHold = .unknown)
    /// The name is only known if it's a single server's turn.
    case transferStalled(serverName: String?)
    case restartNeeded

    public enum Severity: Int, Sendable, Comparable {
        case info, warning, critical
        public static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
    }

    public var id: String {
        switch self {
        case .folderFailed(let id, _, _, _): "folder-failed:\(id)"
        case .filesFailed(let id, _, _, _): "files-failed:\(id)"
        case .unexpectedLocalChanges(let id, _, _): "local-changes:\(id)"
        case .unexpectedServerChanges(let id, _, _): "server-changes:\(id)"
        case .folderNotShared(let id, _): "not-shared:\(id)"
        case .folderNotAccepted(let id, _, let server, _): "not-accepted:\(id):\(server)"
        case .folderPausedOnServer(let id, _, let server, _, _): "paused-remotely:\(id):\(server)"
        case .serverUnreachable(let server, _, _, _): "unreachable:\(server)"
        case .serverUsesRelay(let server, _): "relay:\(server)"
        case .itemsNotTaken(let id, _, let server, _, _, _, _): "not-taken:\(id):\(server)"
        case .transferStalled: "stalled"
        case .restartNeeded: "restart-needed"
        }
    }

    public var severity: Severity {
        switch self {
        case .folderFailed: .critical
        case .itemsNotTaken(_, _, _, _, _, _, .busy): .info
        case .filesFailed, .unexpectedLocalChanges, .unexpectedServerChanges, .folderNotAccepted, .itemsNotTaken, .transferStalled: .warning
        case .serverUnreachable(_, _, let reason, _):
            switch reason {
            case .notAccepted, .wrongDevice, .hostNotFound, .encryptionMismatch: .warning
            default: .info // A sleeping server is normal, not an alarm.
            }
        case .folderPausedOnServer(_, _, _, _, let missing): missing > 0 ? .warning : .info
        case .folderNotShared, .serverUsesRelay, .restartNeeded: .info
        }
    }

    public var title: String {
        switch self {
        case .folderFailed(_, let name, _, let failure):
            switch failure {
            case .missing(let volume?): "“\(volume)” isn’t connected"
            case .missing(nil): "“\(name)” can’t be found"
            case .markerMissing: "“\(name)” looks different than before"
            case .blockedByMacOS: "macOS is blocking “\(name)”"
            case .noPermission: "“\(name)” can’t be opened"
            case .diskFull: "Not enough disk space"
            case .invalidIgnorePattern: "“\(name)” has an invalid ignore pattern"
            case .other: "“\(name)” stopped syncing"
            }
        case .filesFailed(_, let name, let count, _): count == 1 ? "1 item in “\(name)” can’t sync" : "\(count.formatted()) items in “\(name)” can’t sync"
        case .unexpectedLocalChanges(_, let name, let count): count == 1 ? "1 local change in “\(name)”" : "\(count.formatted()) local changes in “\(name)”"
        case .unexpectedServerChanges(_, let name, let count): count == 1 ? "1 change on the server in “\(name)”" : "\(count.formatted()) changes on the server in “\(name)”"
        case .folderNotShared(_, let name): "“\(name)” isn’t shared with a server"
        case .folderNotAccepted(_, let name, _, let server): "\(server) hasn’t accepted “\(name)”"
        case .folderPausedOnServer(_, let name, _, let server, _): "“\(name)” is paused on \(server)"
        case .serverUnreachable(_, let name, let reason, _):
            switch reason {
            case .notAccepted: "\(name) hasn’t approved this Mac yet"
            case .staleConnection: "\(name) is stuck on an old connection"
            case .wrongDevice: "\(name) has a different device ID"
            case .encryptionMismatch: "Encryption doesn’t match on \(name)"
            default: "Can’t reach \(name)"
            }
        case .serverUsesRelay(_, let name): "Connected to \(name) through a relay"
        case .itemsNotTaken(_, let name, _, let server, _, _, .busy(let activity)):
            switch activity {
            case .scanning: "\(server) is checking “\(name)”"
            case .cleaning: "\(server) is cleaning up “\(name)”"
            case .preparing: "\(server) is preparing “\(name)”"
            }
        case .itemsNotTaken(_, let name, _, let server, let count, _, _): count == 1 ? "1 item in “\(name)” hasn’t reached \(server)" : "\(count.formatted()) items in “\(name)” haven’t reached \(server)"
        case .transferStalled(let server): "\(server ?? "Syncing") has stopped making progress"
        case .restartNeeded: "Restart Syncthing to finish"
        }
    }

    public var message: String {
        switch self {
        case .folderFailed(_, _, let path, let failure):
            switch failure {
            case .missing(.some): "Syncing continues by itself when the disk is back."
            case .missing(nil): "There’s no folder at \(Self.abbreviated(path)). If you moved it, choose its new location."
            case .markerMissing: "The hidden .stfolder marker is gone, so syncing stopped to protect the server’s copy. Continue only if the folder’s contents look right."
            case .blockedByMacOS: "Syncthing needs Full Disk Access to read this location."
            case .noPermission: "Your account doesn’t have permission to read or write \(Self.abbreviated(path))."
            case .diskFull: "Free up space on this Mac and syncing continues by itself."
            case .invalidIgnorePattern(let detail): detail
            case .other(let detail): detail.prefix(1).uppercased() + detail.dropFirst()
            }
        case .filesFailed(_, _, _, let sample): sample ?? "Open the list to see what went wrong."
        case .unexpectedLocalChanges: "This folder only receives, so changes made on this Mac aren’t uploaded."
        case .unexpectedServerChanges: "This folder only sends, so changes made on the server aren’t downloaded."
        case .folderNotShared: "Nothing is synced until you choose where it should go."
        case .folderNotAccepted: "Accept the folder in Syncthing on the server to start syncing it."
        case .folderPausedOnServer(_, _, _, _, missing: 0): "Resume it there to continue syncing."
        case .folderPausedOnServer(_, _, _, _, let missing): "\(missing == 1 ? "1 item is" : "\(missing.formatted()) items are") waiting for it. Resume it there to continue syncing."
        case .serverUnreachable(_, let name, let reason, _): reason.explanation(server: name)
        case .serverUsesRelay: "Relays are slower. Open port 22000 (TCP and UDP) in the server’s firewall for a direct connection."
        case .itemsNotTaken(_, _, _, let server, let count, _, .busy(let activity)):
            Self.remoteBusyMessage(server: server, count: count, activity: activity)
        case .itemsNotTaken(_, _, _, let server, _, _, .failed(let reasons, let causes)):
            Self.remoteFailureMessage(server: server, reasons: reasons, causes: causes)
        case .itemsNotTaken(_, _, _, _, let count, isEncrypted: true, .unknown): "It’s connected but doesn’t take \(count == 1 ? "it" : "them"). Syncthing there may still be checking its files, which can take a while. Its disk may also be full. If \(count == 1 ? "it was" : "they were") changed in two places at once, sending \(count == 1 ? "it" : "them") again helps."
        case .itemsNotTaken(_, _, _, _, let count, isEncrypted: false, .unknown): "It’s connected but hasn’t taken \(count == 1 ? "it" : "them") yet. Syncthing there may still be checking its files or busy, its disk may be full, or it may not be allowed to write there."
        case .transferStalled(let server):
            "\(server == nil ? "Your servers are" : "It’s") connected, but no data has moved for a few minutes. Restarting Syncthing on this Mac makes a new connection. If that doesn’t help, restart it on the server."
        case .restartNeeded: "A changed setting takes effect after a restart. Syncing pauses for a few seconds."
        }
    }

    /// Fixes on offer, most useful first.
    public var actions: [ProblemAction] {
        switch self {
        case .folderFailed(let id, _, _, let failure):
            switch failure {
            case .missing(.some): [.rescan(folderID: id)]
            case .missing(nil): [.chooseLocation(folderID: id), .rescan(folderID: id)]
            case .markerMissing: [.revealFolder(folderID: id), .restoreMarker(folderID: id)]
            case .blockedByMacOS: [.allowFullDiskAccess, .rescan(folderID: id)]
            case .noPermission, .other: [.revealFolder(folderID: id), .rescan(folderID: id)]
            case .diskFull: [.manageStorage, .rescan(folderID: id)]
            case .invalidIgnorePattern: [.editIgnorePatterns(folderID: id)]
            }
        case .filesFailed(let id, _, _, _): [.showFailedItems(folderID: id), .rescan(folderID: id)]
        case .unexpectedLocalChanges(let id, _, _): [.revertLocalChanges(folderID: id), .openFolderSettings(folderID: id)]
        case .unexpectedServerChanges(let id, _, _): [.overrideServerChanges(folderID: id), .openFolderSettings(folderID: id)]
        case .folderNotShared(let id, _): [.openFolderSettings(folderID: id)]
        case .folderNotAccepted, .folderPausedOnServer: []
        case .serverUnreachable(let id, _, let reason, _):
            switch reason {
            case .notAccepted: [.approveThisMac(id), .copyThisDeviceID, .openServerSettings(id)]
            case .noRoute: [.allowLocalNetwork, .openServerSettings(id)]
            case .macOffline: []
            case .hostNotFound, .wrongDevice, .notDiscovered, .encryptionMismatch: [.openServerSettings(id), .reconnect(id)]
            case .unknown, .staleConnection, .connectionRefused, .noResponse: [.reconnect(id), .openServerSettings(id)]
            }
        case .serverUsesRelay(let id, _): [.openServerSettings(id)]
        case .itemsNotTaken(_, _, _, _, _, _, .busy): [.showRemainingItems]
        case .itemsNotTaken(_, _, let server, _, _, _, .failed): [.showRemainingItems, .openServerSettings(server)]
        case .itemsNotTaken(let id, _, let server, _, _, let isEncrypted, .unknown): isEncrypted ? [.sendAgain(folderID: id, server), .showRemainingItems] : [.showRemainingItems, .openServerSettings(server)]
        case .transferStalled: [.restartEngine]
        case .restartNeeded: [.restartEngine]
        }
    }

    private static func abbreviated(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

    private static func remoteBusyMessage(server: String, count: Int, activity: RemoteHold.Activity) -> String {
        let waiting = count == 1 ? "1 item is" : "\(count.formatted()) items are"
        return switch activity {
        case .scanning: "\(waiting) waiting while \(server) checks its files. Syncing continues by itself once it finishes."
        case .cleaning: "\(waiting) waiting while \(server) cleans up old versions. Syncing continues by itself once it finishes."
        case .preparing: "\(waiting) waiting while \(server) gets ready to sync. Syncing continues by itself."
        }
    }

    public static func remoteFailureMessage(server: String, reasons: [String], causes: [FailedItem.Cause]) -> String {
        let told = "On \(server): \(reasons.prefix(3).joined(separator: " "))"
        if causes.contains(.diskFull) { return "\(told) Syncing continues by itself when there’s space again." }
        if causes.contains(.noPermission) { return "\(told) The user that runs Syncthing there may not write to this folder." }
        return told
    }
}

extension OfflineReason {
    /// One sentence that says what is wrong and, where possible, what to do about it.
    public func explanation(server: String) -> String {
        switch self {
        case .unknown: "Syncing continues as soon as it’s back."
        case .macOffline: "This Mac isn’t connected to a network."
        case .notAccepted: "Add this Mac’s device ID to Syncthing on \(server) to connect. If it’s listed there already, it may be paused."
        case .staleConnection: "It hasn’t noticed yet that the last connection broke off, for example because this Mac changed networks. It does so within 5 minutes and then connects again."
        case .connectionRefused(let port): "The server is on, but Syncthing isn’t answering there. It may be stopped, or a firewall may be blocking port \(String(port))."
        case .noResponse(let port): "The server doesn’t answer. It may be off, or a firewall may be blocking port \(String(port))."
        case .hostNotFound(let host): "There’s no server called “\(host)”. Check the address for typos."
        case .noRoute: "This Mac has no route to the server. If it’s on your own network, allow local network access for Syncthing."
        case .wrongDevice: "Another device answers at this address. If you reinstalled the server, remove it here and add it again."
        case .notDiscovered: "Syncthing hasn’t found it yet. Adding its address makes connecting faster and more reliable."
        case .encryptionMismatch: "A folder has a different encryption password there, or is encrypted on one side only. If you mistyped the password, remove the folder here and add it again. \(server) disconnects until that’s fixed."
        }
    }
}

public enum ProblemAction: Sendable, Equatable, Hashable {
    case rescan(folderID: String)
    case chooseLocation(folderID: String)
    case revealFolder(folderID: String)
    case restoreMarker(folderID: String)
    case showFailedItems(folderID: String)
    case showRemainingItems
    case sendAgain(folderID: String, DeviceID)
    case editIgnorePatterns(folderID: String)
    case revertLocalChanges(folderID: String)
    case overrideServerChanges(folderID: String)
    case openFolderSettings(folderID: String)
    case openServerSettings(DeviceID)
    case reconnect(DeviceID)
    /// Only possible on a server with `hasLogin`.
    case approveThisMac(DeviceID)
    case copyThisDeviceID
    case allowFullDiskAccess
    case allowLocalNetwork
    case manageStorage
    case restartEngine

    public var label: String {
        switch self {
        case .rescan: "Try Again"
        case .chooseLocation: "Choose Location…"
        case .revealFolder: "Show in Finder"
        case .restoreMarker: "Continue Syncing…"
        case .showFailedItems, .showRemainingItems: "Show Items"
        case .sendAgain: "Send Again"
        case .editIgnorePatterns: "Edit Patterns…"
        case .revertLocalChanges: "Undo Local Changes…"
        case .overrideServerChanges: "Replace on Server…"
        case .openFolderSettings: "Folder Settings…"
        case .openServerSettings: "Server Settings…"
        case .reconnect: "Reconnect"
        case .approveThisMac: "Approve This Mac"
        case .copyThisDeviceID: "Copy Device ID"
        case .allowFullDiskAccess: "Allow Access…"
        case .allowLocalNetwork: "Open Privacy Settings…"
        case .manageStorage: "Manage Storage…"
        case .restartEngine: "Restart Syncthing"
        }
    }

    /// These change or discard files, so the interface confirms them first.
    public var needsConfirmation: Bool {
        switch self {
        case .restoreMarker, .revertLocalChanges, .overrideServerChanges: true
        default: false
        }
    }
}
