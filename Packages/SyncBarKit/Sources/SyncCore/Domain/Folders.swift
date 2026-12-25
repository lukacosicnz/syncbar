import Foundation
import SyncthingKit

public struct Folder: Sendable, Equatable, Identifiable {
    public var id: String
    public var label: String
    /// Absolute path with `~` already expanded.
    public var path: String
    public var direction: Direction
    public var state: State
    public var isPaused: Bool

    /// Everything in the folder, on any device.
    public var totalBytes: Int64
    public var totalFiles: Int
    /// Still to be downloaded to this Mac.
    public var neededBytes: Int64
    public var neededItems: Int
    public var neededDeletes: Int
    /// Still to be uploaded to at least one server.
    public var outgoingBytes: Int64
    public var outgoingItems: Int

    public var failedItems: Int
    /// Items changed locally in a receive-only folder.
    public var unexpectedLocalChanges: Int
    public var lastScan: Date?
    public var lastChange: LastChange?
    public var sharedWith: [DeviceID]
    /// Those of `sharedWith` that only get an encrypted copy.
    public var encryptedFor: Set<DeviceID>
    /// Connected servers that haven't confirmed yet that they take part. What they have isn't known either.
    public var awaiting: Set<DeviceID> = []
    public var configuration: FolderSettings

    public struct LastChange: Sendable, Equatable {
        public var name: String
        public var at: Date
        public var wasDeleted: Bool
        public init(name: String, at: Date, wasDeleted: Bool) {
            self.name = name
            self.at = at
            self.wasDeleted = wasDeleted
        }
    }

    public enum Direction: String, Sendable, CaseIterable, Codable {
        case both = "sendreceive"
        case sendOnly = "sendonly"
        case receiveOnly = "receiveonly"
        case receiveEncrypted = "receiveencrypted"
    }

    public enum State: Sendable, Equatable {
        case upToDate
        case waiting
        case scanning(progress: Double?)
        case preparing
        case syncing
        case cleaning
        case paused
        /// Has things to fetch, but nobody is online to provide them.
        case outOfDate
        case failed(FolderFailure)
        case unknown
    }

    public init(id: String, label: String, path: String, direction: Direction = .both, state: State = .upToDate, isPaused: Bool = false,
                totalBytes: Int64 = 0, totalFiles: Int = 0, neededBytes: Int64 = 0, neededItems: Int = 0, neededDeletes: Int = 0,
                outgoingBytes: Int64 = 0, outgoingItems: Int = 0, failedItems: Int = 0, unexpectedLocalChanges: Int = 0,
                lastScan: Date? = nil, lastChange: LastChange? = nil, sharedWith: [DeviceID] = [], encryptedFor: Set<DeviceID> = [], configuration: FolderSettings = .init()) {
        self.id = id
        self.label = label
        self.path = path
        self.direction = direction
        self.state = state
        self.isPaused = isPaused
        self.totalBytes = totalBytes
        self.totalFiles = totalFiles
        self.neededBytes = neededBytes
        self.neededItems = neededItems
        self.neededDeletes = neededDeletes
        self.outgoingBytes = outgoingBytes
        self.outgoingItems = outgoingItems
        self.failedItems = failedItems
        self.unexpectedLocalChanges = unexpectedLocalChanges
        self.lastScan = lastScan
        self.lastChange = lastChange
        self.sharedWith = sharedWith
        self.encryptedFor = encryptedFor
        self.configuration = configuration
    }

    public var name: String { label.isEmpty ? id : label }
    public var url: URL { URL(filePath: path, directoryHint: .isDirectory) }
    public var remainingBytes: Int64 { max(neededBytes, outgoingBytes) }

    /// How much of this folder is in sync everywhere, 0…1.
    public var completion: Double {
        guard totalBytes > 0 else { return neededItems + outgoingItems > 0 ? 0 : 1 }
        return min(1, max(0, 1 - Double(remainingBytes) / Double(totalBytes)))
    }
}

public enum FolderFailure: Sendable, Equatable {
    /// The folder is gone. `volume` is set when it lives on a disk that isn't connected.
    case missing(volume: String?)
    /// `.stfolder` is gone: usually a different or emptied disk, so Syncthing refuses to sync deletions.
    case markerMissing
    /// macOS privacy protection ("operation not permitted").
    case blockedByMacOS
    case noPermission
    case diskFull
    case invalidIgnorePattern(String)
    case other(String)
}

/// The editable part of a folder's configuration.
public struct FolderSettings: Sendable, Equatable {
    public enum PullOrder: String, Sendable, CaseIterable {
        case random, alphabetic, smallestFirst, largestFirst, oldestFirst, newestFirst
    }
    public enum Versioning: Sendable, Equatable {
        case off
        /// Keep files deleted or replaced by the server for a number of days (0 = forever).
        case trash(days: Int)
        /// Keep a number of old copies of every file.
        case simple(copies: Int)
        /// Keep versions that thin out over time, up to a maximum age in days (0 = forever).
        case staggered(maxDays: Int)
        /// Set up elsewhere in a way this app only displays.
        case custom(String)
    }

    public var watchesForChanges = true
    /// Seconds between full scans; 0 turns them off.
    public var rescanInterval = 3600
    public var ignoresPermissions = false
    public var order: PullOrder = .random
    public var versioning: Versioning = .off
    /// Stop syncing when less than this share of the disk is free, in percent. `nil` if an amount was set
    /// elsewhere instead, which is then left alone.
    public var minimumFreeDiskPercent: Double? = 1

    public init() {}
}

/// A single file that couldn't be synced.
public struct FailedItem: Sendable, Hashable, Identifiable {
    /// Causes that lie outside of Syncthing, where there's something to do about them.
    public enum Cause: Sendable, Hashable, CaseIterable { case blockedByMacOS, noPermission, diskFull, sameNameInOtherCase }

    public var folderID: String
    /// Empty for the folder itself.
    public var path: String
    public var reason: String
    public var cause: Cause?
    public var id: String { folderID + "\u{0}" + path }
    public init(folderID: String, path: String, reason: String, cause: Cause? = nil) {
        self.folderID = folderID
        self.path = path
        self.reason = reason
        self.cause = cause
    }
}
