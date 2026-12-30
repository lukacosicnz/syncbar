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
    public enum Phase: Equatable, Sendable { case checking, ready, waiting, review, blocked }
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
    public var reviews: [GitBranchReview] = []
    var submodules: [String] = []
}

/// An approval is specific to the displayed tips, checkout identities and index.
/// The service recomputes eligibility before it honors an approval.
public struct GitBranchReview: Equatable, Identifiable, Sendable {
    public enum Kind: Equatable, Sendable { case commit, divergent, rewound, occupied, collision, checkout }
    public enum Destination: Equatable, Sendable { case mac, server }
    public let name: String
    public var id: String { name }
    public let kind: Kind
    public let localTip: String?
    public let remoteTip: String?
    public let destination: Destination?
    public var localBranch: String? = nil
    public var remoteBranch: String? = nil
    let localIdentity: String
    let remoteIdentity: String
    let checkpoint: GitCheckpoint
    var remoteCheckpoint: GitCheckpoint? = nil
    let files: String
    var remoteFiles: String? = nil
}

/// The active checkout can be verified while another branch still needs review.
struct GitHandoffRecord: Equatable, Codable, Sendable {
    var handoff: GitHandoff
    var access: GitHandoffAccess
    var localIdentity: String
    var remoteIdentity: String
    var baseline: GitCheckpoint
    // Optional for installations that predate branch tracking and delivery receipts.
    var agreedBranches: [String: String]?
    var delivery: GitStageDelivery?
}

struct GitCheckpoint: Equatable, Codable, Sendable {
    let revision: GitHandoffStatus.Revision
    let index: String
}

/// Written before applying a staging-only transfer. The receiver has a matching
/// one-use receipt only after the Git transaction and index replacement completed.
struct GitStageDelivery: Equatable, Codable, Sendable {
    let id: String
    let fromMac: Bool
    let before: GitCheckpoint
    let staged: GitCheckpoint

    init?(fromMac: Bool, before: GitCheckpoint, staged: GitCheckpoint) {
        guard !before.revision.commit.isEmpty, before.revision == staged.revision,
              before.index != staged.index else { return nil }
        id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        self.fromMac = fromMac
        self.before = before
        self.staged = staged
    }
}
