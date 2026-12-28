import Foundation
import SyncthingKit

public struct GitHandoffAutomation: Sendable, Equatable {
    public var isEnabled = false
    public var createsCheckouts = false
    public var isScanning = false
    public var message: String?
    public var skipped: [String: String] = [:]
    public var excluded: [String] = []

    public init() {}
}

struct GitDiscoverySettings: Codable, Equatable, Sendable {
    let serverID: DeviceID
    let access: GitHandoffAccess
    var enabled: Bool
    var excluded: Set<String> = []
    // Absent on older installations, where the user only agreed to pair
    // existing checkouts. Creating a .git directory needs its own opt-in.
    var createsCheckouts: Bool?
}

/// One existing checkout, addressed relative to a two-device Syncthing share.
public struct GitHandoff: Codable, Equatable, Identifiable, Sendable {
    public let folderID: String
    public let serverID: DeviceID
    /// Empty for a checkout which is itself the shared folder.
    public let path: String
    public var id: String { [folderID, serverID.rawValue, path].joined(separator: "\u{0}") }

    public init(folderID: String, serverID: DeviceID, path: String) {
        self.folderID = folderID
        self.serverID = serverID
        self.path = path
    }
}

public struct GitHandoffStatus: Equatable, Identifiable, Sendable {
    public enum Phase: Equatable, Sendable { case checking, ready, waiting, blocked }
    public struct Revision: Equatable, Codable, Sendable {
        public let branch: String
        public let commit: String
    }

    public let handoff: GitHandoff
    public var id: String { handoff.id }
    public let phase: Phase
    public let message: String
    public var local: Revision?
    public var remote: Revision?
    public var checkedAt: Date?
}

/// The last *verified* common state. A changed branch, commit or staging area on both
/// devices has no automatic winner, even if one side's timestamp is newer.
struct GitHandoffRecord: Equatable, Codable, Sendable {
    var handoff: GitHandoff
    var access: GitHandoffAccess
    var localIdentity: String
    var remoteIdentity: String
    var baseline: GitCheckpoint
}

struct GitCheckpoint: Equatable, Codable, Sendable {
    let revision: GitHandoffStatus.Revision
    let index: String
}
