import EngineKit
import Foundation
import ServerSetup
import SyncthingKit

/// What the user filled in when adding or editing a folder.
public struct FolderDraft: Sendable, Equatable {
    /// `nil` for a new folder: an ID is generated. Set when accepting a folder a server offers.
    public var id: String?
    public var label: String
    public var path: String
    public var direction: Folder.Direction
    public var serverIDs: Set<DeviceID>
    public var settings: FolderSettings
    /// Only applied when adding; later edits go through `setIgnorePatterns`.
    public var ignorePatterns: [String]
    /// Encrypts the copy on untrusted servers. One per folder, because every trusted device must use the
    /// same one. `nil` keeps the current password, or makes a strong new one the first time it's needed.
    public var encryptionPassword: String?

    public init(id: String? = nil, label: String = "", path: String = "", direction: Folder.Direction = .both,
                serverIDs: Set<DeviceID> = [], settings: FolderSettings = .init(), ignorePatterns: [String] = IgnorePreset.macOS.patterns,
                encryptionPassword: String? = nil) {
        self.id = id
        self.label = label
        self.path = path
        self.direction = direction
        self.serverIDs = serverIDs
        self.settings = settings
        self.ignorePatterns = ignorePatterns
        self.encryptionPassword = encryptionPassword
    }

    public init(_ folder: Folder) {
        self.init(id: folder.id, label: folder.label, path: folder.path, direction: folder.direction,
                  serverIDs: Set(folder.sharedWith), settings: folder.configuration, ignorePatterns: [])
    }
}

public struct ServerDraft: Sendable, Equatable {
    public var id: DeviceID
    public var name: String
    /// Empty means `dynamic`.
    public var addresses: [String]
    public var limits: SpeedLimits
    public var acceptsFoldersAutomatically: Bool
    public var compression: String
    /// See `Server.isUntrusted`. Can only change while no folder is shared with the server: a readable copy
    /// that already exists there wouldn't become unreadable.
    public var isUntrusted: Bool

    public init(id: DeviceID, name: String, addresses: [String] = [], limits: SpeedLimits = .init(),
                acceptsFoldersAutomatically: Bool = false, compression: String = "always", isUntrusted: Bool = false) {
        self.id = id
        self.name = name
        self.addresses = addresses
        self.limits = limits
        self.acceptsFoldersAutomatically = acceptsFoldersAutomatically
        self.compression = compression
        self.isUntrusted = isUntrusted
    }

    public init(_ server: Server) {
        self.init(id: server.id, name: server.name, addresses: server.addresses, limits: server.limits,
                  acceptsFoldersAutomatically: server.acceptsFoldersAutomatically, compression: server.compression, isUntrusted: server.isUntrusted)
    }
}

/// Ready-made ignore patterns. `(?d)` lets Syncthing delete a match that is in the way of removing its folder.
public enum IgnorePreset: String, Sendable, CaseIterable, Identifiable {
    case macOS, git, developer, temporary
    /// Visible and reversible in both folder pickers. Never change an existing share in the background.
    public static let suggested: Set<Self> = [.macOS, .git]
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .macOS: "macOS housekeeping files"
        case .git: "Git data (.git)"
        case .developer: "Developer build folders"
        case .temporary: "Temporary files"
        }
    }
    public var explanation: String {
        switch self {
        case .macOS: ".DS_Store, Spotlight and Trash data that means nothing on a server"
        case .git: "Keep Git history local. Source files still sync. Set this on each device."
        case .developer: "node_modules, .build, DerivedData, target, virtual environments"
        case .temporary: "Partial downloads, editor swap and backup files"
        }
    }
    public var patterns: [String] {
        switch self {
        case .macOS: ["(?d).DS_Store", "(?d)._*", "(?d).Spotlight-V100", "(?d).Trashes", "(?d).fseventsd", "(?d).TemporaryItems", "(?d).DocumentRevisions-V100"]
        // A repository may hold the only copy of a commit or stash. Never allow parent deletion to remove it.
        case .git: [".git"]
        case .developer: ["(?d)node_modules", "(?d).build", "(?d)DerivedData", "(?d)target", "(?d).venv", "(?d)__pycache__", "(?d).gradle", "(?d).next"]
        case .temporary: ["(?d)*.tmp", "(?d)*.swp", "(?d)*~", "(?d)*.part", "(?d)*.crdownload", "(?d)*.download"]
        }
    }
}

/// An item still on its way, for the "what's left" list.
public struct PendingItem: Sendable, Hashable, Identifiable {
    public var folderID: String
    public var path: String
    public var bytes: Int64
    public var isDeletion: Bool
    /// `nil` when it is coming to this Mac, otherwise the server it is going to.
    public var destination: DeviceID?
    public var id: String { "\(folderID)\u{0}\(path)\u{0}\(destination?.rawValue ?? "")" }
    public init(folderID: String, path: String, bytes: Int64, isDeletion: Bool, destination: DeviceID?) {
        self.folderID = folderID
        self.path = path
        self.bytes = bytes
        self.isDeletion = isDeletion
        self.destination = destination
    }
}

/// Two versions of the same file: both sides changed it before they could sync.
public struct ConflictedFile: Sendable, Hashable, Identifiable {
    public struct Version: Sendable, Hashable {
        /// `nil` if there's no such file on this Mac.
        public var changedAt: Date?
        /// Name of the device that made the change. `nil` where that isn't certain.
        public var device: String?
        public var bytes: Int64?
        public init(changedAt: Date? = nil, device: String? = nil, bytes: Int64? = nil) {
            self.changedAt = changedAt
            self.device = device
            self.bytes = bytes
        }
    }

    public var folderID: String
    public var folderName: String
    /// Path of the current version, relative to the folder.
    public var path: String
    /// Path of the version that lost, `name.sync-conflict-<date>-<time>-<device>.ext`. The device is the one that won.
    public var conflictPath: String
    public var current: Version
    public var other: Version
    public var hasBoth: Bool { current.changedAt != nil && other.changedAt != nil }

    /// Includes worktree pointer files named .git. Ordinary project files like .gitignore are safe to review.
    var rootIsGitData = false
    public var gitDirectory: String? { rootIsGitData ? "" : Self.gitDirectory(in: path) }

    static func gitDirectory(in path: String) -> String? {
        let parts = path.split(separator: "/")
        guard let index = parts.firstIndex(where: { $0.lowercased() == ".git" }) else { return nil }
        return parts[...index].joined(separator: "/")
    }

    /// Copy only literal, root-relative rules. Never turn a filename into a wildcard or a second rule.
    public var repositoryIgnorePattern: String? {
        guard let directory = gitDirectory else { return nil }
        let parent = (directory as NSString).deletingLastPathComponent
        guard !parent.isEmpty, parent.last?.isWhitespace == false,
              parent.allSatisfy({ $0.isLetter || $0.isNumber || " ._-/".contains($0) }),
              !parent.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return "/" + parent
    }

    /// Reuse the unique timestamp and device suffix, including for multiple copies of the same file.
    public var savedCopyName: String {
        let name = (conflictPath as NSString).lastPathComponent
        return name.replacingOccurrences(of: ".sync-conflict-", with: ".saved-")
    }
    public var id: String { folderID + "\u{0}" + conflictPath }
    public init(folderID: String, folderName: String, path: String, conflictPath: String, current: Version, other: Version) {
        self.folderID = folderID
        self.folderName = folderName
        self.path = path
        self.conflictPath = conflictPath
        self.current = current
        self.other = other
    }
}

public enum ConflictChoice: Sendable, Equatable {
    /// Rename the conflict copy alongside the original. Nothing goes to the Trash.
    case keepBoth
    /// Move the conflict copy to the Trash.
    case keepCurrent
    /// Move the current file to the Trash and put the conflict copy in its place.
    case useConflictCopy
}

/// Everything the interface can ask for. The live implementation is `SyncSession`; `DemoService`
/// stands in for previews, screenshots and UI tests.
public protocol SyncService: AnyObject, Sendable {
    /// Current state first, then every change.
    func snapshots() async -> AsyncStream<SyncSnapshot>
    func apply(_ settings: AppSettings) async
    /// Someone is looking at live numbers: sample faster while true.
    func setAttentive(_ isAttentive: Bool) async

    // The daemon
    func existingEngine() async -> ExistingEngine?
    /// Installs if needed, then starts.
    func installEngine() async -> AsyncThrowingStream<InstallStep, any Error>
    func startEngine() async throws
    func stopEngine() async throws
    func restartEngine() async throws
    /// Moves the web interface out of the way of a program that took its port.
    func moveEngineToFreePort() async throws
    func setEngineOptions(_ options: EngineOptions) async throws
    func checkForEngineUpdate() async throws
    func installEngineUpdate() async throws
    /// Rebuilds Syncthing's index from the files on disk. The old one is kept as a backup.
    func resetIndex() async throws
    /// Removes the daemon and its launch agent. Keeps the configuration and every synced file.
    func removeEngine() async throws
    func engineLog(lines: Int) async -> String
    /// Plain text safe to share: no API key, no full device IDs, no home folder path.
    func diagnostics() async -> String

    // Syncing
    func pause(until date: Date?) async throws
    func resume() async throws
    func rescan(folderID: String?) async throws

    // Folders
    func addFolder(_ draft: FolderDraft) async throws
    func updateFolder(_ draft: FolderDraft) async throws
    func removeFolder(_ id: String) async throws
    func setFolder(_ id: String, paused: Bool) async throws
    func moveFolder(_ id: String, to path: String) async throws
    func restoreMarker(_ folderID: String) async throws
    func revertLocalChanges(_ folderID: String) async throws
    /// Makes the server's copy of a send-only folder match this Mac again.
    func overrideServerChanges(_ folderID: String) async throws
    func ignorePatterns(_ folderID: String) async throws -> [String]
    func setIgnorePatterns(_ folderID: String, _ patterns: [String]) async throws
    func enableGitHandoff(_ handoff: GitHandoff) async throws
    func setAutomaticGitHandoff(folderID: String, enabled: Bool) async throws
    func setGitCheckoutCreation(folderID: String, enabled: Bool) async throws
    func setGitAutoMerge(_ handoff: GitHandoff, enabled: Bool) async throws
    func checkAllGitHandoffs(folderID: String) async throws
    func checkGitHandoff(_ handoff: GitHandoff) async throws
    func resolveGitBranch(_ review: GitBranchReview, updating destination: GitBranchReview.Destination?,
                          worktree: GitWorktreeResolution, in handoff: GitHandoff) async throws
    func disableGitHandoff(_ handoff: GitHandoff) async throws
    /// Self-contained prompt with full local/remote Git Handoff context to hand to an AI assistant.
    /// Pass `path: nil` to include every outstanding (non-Ready) repository in the folder.
    func gitHandoffAIPrompt(folderID: String, path: String?) async -> String
    func failedItems(_ folderID: String?) async throws -> [FailedItem]
    /// What fails on a server, in its own words. Looks there over SSH without asking for a password, and finds nothing
    /// on servers that this app can't log in to.
    func failedItems(on server: DeviceID) async throws -> [FailedItem]
    /// Has a server with encrypted copies take files that it has passed over.
    func sendAgain(_ folderID: String, to server: DeviceID) async throws
    /// The password that protects the folder on untrusted servers; `nil` if it isn't on any.
    func encryptionPassword(_ folderID: String) async throws -> String?
    /// What still has to be synced, to this Mac and to each server.
    /// - Parameter limit: for each destination, so that a long list for one server doesn't hide what another is missing.
    func pendingItems(limit: Int) async throws -> [PendingItem]
    func conflicts() async throws -> [ConflictedFile]
    func resolve(_ conflict: ConflictedFile, _ choice: ConflictChoice) async throws

    // Servers
    func addServer(_ draft: ServerDraft) async throws
    func updateServer(_ draft: ServerDraft) async throws
    /// - Parameter undoingSetUp: first removes what `setUpServer` created on the server: Syncthing and its
    ///   service, unless other Macs use them too. Synced files stay. Only possible with an `sshTarget`.
    func removeServer(_ id: DeviceID, undoingSetUp: Bool) async throws
    func setServer(_ id: DeviceID, paused: Bool) async throws
    func reconnect(_ id: DeviceID) async throws
    /// Makes a server accept this Mac and take part in the folders it shares with it. Only possible with an `sshTarget`.
    func approveThisMac(on server: DeviceID) async throws
    func sshHosts() async -> [SSHHost]
    func setUpServer(_ request: ServerSetupRequest) async -> AsyncThrowingStream<ServerSetupEvent, any Error>
    func manualServerCommands(_ request: ServerSetupRequest) async -> String
    /// Every pair of servers with a folder in common, and whether they sync it directly with each other.
    /// Looks on the servers over SSH, so it takes a moment. Never asks for a password.
    func serverLinks() async -> [ServerLink]
    /// Introduces two servers to each other and shares their common folders between them, encrypted where one
    /// of them is untrusted. `targets` says how to reach servers that weren't set up by this app.
    func connectServers(_ link: ServerLink, targets: [DeviceID: SSHTarget]) async throws
    /// How this app logs in to the server: the way it set it up, or what the user entered.
    func sshTarget(for server: DeviceID) async -> SSHTarget?
    /// Logs in, makes sure that it's this server, and remembers the way for later. `nil` forgets it.
    func setSSHTarget(_ target: SSHTarget?, for server: DeviceID) async throws
    /// How busy the server is, every few seconds for as long as somebody listens. Looks there over SSH without
    /// ever asking for a password. `nil` without an `sshTarget`.
    func health(of server: DeviceID) async -> AsyncThrowingStream<ServerHealth, any Error>?
    /// All folders on a server, whether this Mac has them or not. Looks there over SSH, so it needs an `sshTarget`.
    /// - Parameter mayAsk: whether ssh may ask for a password. If not, it fails instead.
    func folders(on server: DeviceID, mayAsk: Bool) async throws -> [ServerFolder]

    // Requests from other devices
    /// `path` is where an offered folder should go; ignored for devices. `password` is needed for folders the
    /// server only has an encrypted copy of.
    func accept(_ request: IncomingRequest, path: String?, password: String?) async throws
    func dismiss(_ request: IncomingRequest) async throws

    func trafficHistory(days: Int) async -> [TrafficDay]
    /// Undoes anything that only makes sense while the app is running, such as an automatic pause.
    func prepareToQuit() async
}

extension SyncService {
    public func removeServer(_ id: DeviceID) async throws { try await removeServer(id, undoingSetUp: false) }
    public func accept(_ request: IncomingRequest, path: String?) async throws { try await accept(request, path: path, password: nil) }
    public func resolveGitBranch(_ review: GitBranchReview, updating destination: GitBranchReview.Destination?, in handoff: GitHandoff) async throws {
        try await resolveGitBranch(review, updating: destination, worktree: .none, in: handoff)
    }
    public func resolveGitBranch(_ review: GitBranchReview, in handoff: GitHandoff) async throws {
        try await resolveGitBranch(review, updating: review.destination, worktree: .none, in: handoff)
    }
}
