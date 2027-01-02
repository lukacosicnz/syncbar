import Foundation
import SyncthingKit

public struct GitHandoffAutomation: Sendable, Equatable {
    public var isEnabled = false
    public var createsCheckouts = false
    public var isScanning = false
    public var message: String?
    public var skipped: [String: String] = [:]
    public var unindexed: Set<String> = []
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
    public var autoMerge = true
    /// The server couldn’t be reached, so this says nothing about the repository itself. Always `waiting`.
    public var isUnreachable = false
    var mergeWait: GitMergeWait?
    var submodules: [String] = []
}

/// Read-only status of a linked Git worktree holding an inactive branch.
public struct GitOccupiedWorktree: Equatable, Codable, Sendable {
    public enum State: String, Equatable, Codable, Sendable {
        case clean, dirty, locked, unborn, prunable, invalid
    }

    public let path: String
    public let state: State

    public init(path: String, state: State) {
        self.path = path
        self.state = state
    }

    public var canDetach: Bool { state == .clean }
    public var canRemove: Bool { state == .clean }
}

/// Whether an absent branch's commits are already represented in an agreed surviving branch.
public enum GitBranchMergeStatus: String, Equatable, Codable, Sendable {
    case unmerged
    case ancestor
    case patchMerged
}

/// How an explicit review approval should handle an occupying linked worktree.
public enum GitWorktreeResolution: Equatable, Sendable {
    case none
    case detach
    case remove
}

/// An approval is specific to the displayed tips, checkout identities and index.
/// The service recomputes eligibility before it honors an approval.
public struct GitBranchReview: Equatable, Identifiable, Sendable {
    public enum Kind: Equatable, Sendable { case commit, divergent, rewound, occupied, collision, checkout, deleted }
    public enum Destination: Equatable, Sendable { case mac, server }
    public let name: String
    public var id: String { name }
    public let kind: Kind
    public let localTip: String?
    public let remoteTip: String?
    public let destination: Destination?
    public var localBranch: String? = nil
    public var remoteBranch: String? = nil
    public var localOccupiedWorktree: String? = nil
    public var remoteOccupiedWorktree: String? = nil
    public var localWorktree: GitOccupiedWorktree? = nil
    public var remoteWorktree: GitOccupiedWorktree? = nil
    public var mergeStatus: GitBranchMergeStatus = .unmerged
    public var occupiedWorktree: String? { localOccupiedWorktree ?? remoteOccupiedWorktree }
    public var canUpdateMac: Bool = true
    public var canUpdateServer: Bool = true
    let localIdentity: String
    let remoteIdentity: String
    let checkpoint: GitCheckpoint
    var remoteCheckpoint: GitCheckpoint? = nil
    let files: String
    var remoteFiles: String? = nil

    public func worktree(on side: Destination) -> GitOccupiedWorktree? {
        side == .mac ? localWorktree : remoteWorktree
    }

    public func canUpdateDirectly(on side: Destination) -> Bool {
        side == .mac ? canUpdateMac : canUpdateServer
    }

    public func canDetachWorktree(on side: Destination) -> Bool {
        !canUpdateDirectly(on: side) && worktree(on: side)?.canDetach == true
    }

    public func canRemoveWorktree(on side: Destination) -> Bool {
        kind == .deleted && side == destination && !canUpdateDirectly(on: side) && worktree(on: side)?.canRemove == true
    }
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
    // Existing enrollments and new ones use the same default. Store only an opt-out.
    var autoMergeDisabled: Bool?
    var autoMerge: Bool { autoMergeDisabled != true }
    var pendingMerge: GitPendingMerge?
}

struct GitPreparedMerge: Codable, Equatable, Sendable {
    let git: GitCheckpoint
    let tree: String
}

/// The server moves first. After a disconnect, only this exact prepared commit
/// can finish on a Mac whose branch, reflog and index haven't been replaced.
struct GitPendingMerge: Codable, Equatable, Sendable {
    let before: GitCheckpoint
    let files: String
    let localStamp: String?
    let result: GitPreparedMerge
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
        let ts = UInt32(truncatingIfNeeded: max(0, Int64(Date.now.timeIntervalSince1970)))
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(24)
        id = String(format: "%08x", ts) + suffix
        self.fromMac = fromMac
        self.before = before
        self.staged = staged
    }
}
