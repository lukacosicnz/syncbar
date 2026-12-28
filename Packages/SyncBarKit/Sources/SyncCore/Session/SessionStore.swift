import Foundation
import ServerSetup
import SyncthingKit

/// The session's own memory between launches: things that are neither preferences nor Syncthing's business.
struct SessionMemory: Sendable, Equatable, Codable {
    var pause: PauseRecord?
    var traffic = TrafficLedger()
    var folderSizes: [String: SnapshotContext.Size] = [:]
    /// Limits in effect before slow mode replaced them. Present exactly while slow mode is applied.
    var limitsBeforeSlowMode: SpeedLimits?
    /// Conflicts seen in events, checked against the folder's index before they are shown.
    var knownConflicts: [String: Set<String>] = [:]
    var gitHandoffs: [GitHandoffRecord] = []
    var gitDiscovery: [String: GitDiscoverySettings] = [:]
    /// `IncomingRequest.id`s the user doesn't want to be asked about again.
    var dismissedRequests: Set<String> = []
    /// How to log in to the servers this app has set up. No secrets, just what goes on the command line.
    var sshTargets: [DeviceID: SSHTarget] = [:]
    /// Folders this app shared between two servers, so it can undo that when the folder leaves one of them.
    var directShares: Set<DirectShare> = []
    /// Shares between servers that have to end, if they exist: whoever could say so hasn't been asked yet.
    var unwantedShares: Set<DirectShare> = []
    /// Passwords of folders that aren't on an untrusted server anymore. The encrypted copy may still be there,
    /// and without the password nobody could ever read it, or share the folder with that server again.
    var formerPasswords: [String: String] = [:]
    /// Where folders were that have been removed here, by ID. Added again, they continue with the copies on the servers.
    var formerFolders: [String: String] = [:]

    init() {}

    /// Decodes key by key, so a value added in an update doesn't wipe the rest.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pause = (try? c.decodeIfPresent(PauseRecord.self, forKey: .pause)) ?? nil
        traffic = (try? c.decodeIfPresent(TrafficLedger.self, forKey: .traffic)) ?? TrafficLedger()
        folderSizes = (try? c.decodeIfPresent([String: SnapshotContext.Size].self, forKey: .folderSizes)) ?? [:]
        limitsBeforeSlowMode = (try? c.decodeIfPresent(SpeedLimits.self, forKey: .limitsBeforeSlowMode)) ?? nil
        knownConflicts = (try? c.decodeIfPresent([String: Set<String>].self, forKey: .knownConflicts)) ?? [:]
        gitHandoffs = (try? c.decodeIfPresent([GitHandoffRecord].self, forKey: .gitHandoffs)) ?? []
        gitDiscovery = (try? c.decodeIfPresent([String: GitDiscoverySettings].self, forKey: .gitDiscovery)) ?? [:]
        dismissedRequests = (try? c.decodeIfPresent(Set<String>.self, forKey: .dismissedRequests)) ?? []
        sshTargets = (try? c.decodeIfPresent([DeviceID: SSHTarget].self, forKey: .sshTargets)) ?? [:]
        directShares = (try? c.decodeIfPresent(Set<DirectShare>.self, forKey: .directShares)) ?? []
        unwantedShares = (try? c.decodeIfPresent(Set<DirectShare>.self, forKey: .unwantedShares)) ?? []
        formerPasswords = (try? c.decodeIfPresent([String: String].self, forKey: .formerPasswords)) ?? [:]
        formerFolders = (try? c.decodeIfPresent([String: String].self, forKey: .formerFolders)) ?? [:]
    }
}

struct SessionStore: Sendable {
    /// `nil` keeps everything in memory (tests).
    var file: URL?
    /// Serializes disk writes so periodic background saves never race with forced flushes or each other.
    private let queue = DispatchQueue(label: "SyncCore.SessionStore", qos: .utility)
    /// What was synced lately, which Syncthing forgets with every restart.
    private var history: URL? { file?.deletingLastPathComponent().appending(path: "activity.json") }
    static let historyLength = 500

    init(file: URL?) { self.file = file }

    func load() -> SessionMemory { queue.sync { read(file) ?? SessionMemory() } }
    /// - Returns: whether it worked.
    @discardableResult func save(_ memory: SessionMemory) -> Bool { queue.sync { write(memory, to: file) } }

    func loadActivity() -> [ActivityItem] { queue.sync { read(history) ?? [] } }
    func save(_ activity: [ActivityItem]) { queue.sync { _ = write(Array(activity.prefix(Self.historyLength)), to: history) } }

    /// Encodes and syncs periodic updates off the `SyncSession` actor so syncing traffic doesn't stall snapshots.
    func saveInBackground(memory: SessionMemory?, activity: [ActivityItem]?, onMemoryFailure: (@Sendable () -> Void)? = nil) {
        guard file != nil else { return }
        let trimmedActivity = activity.map { Array($0.prefix(Self.historyLength)) }
        queue.async {
            if let memory, !write(memory, to: file) { onMemoryFailure?() }
            if let trimmedActivity { _ = write(trimmedActivity, to: history) }
        }
    }

    /// Waits for any queued background writes to finish before a synchronous boundary.
    func flush() { queue.sync {} }

    private func read<T: Decodable>(_ file: URL?) -> T? {
        guard let file, let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// Written next to the old file and swapped in, and private from the first byte: it can hold passwords.
    private func write(_ value: some Encodable, to file: URL?) -> Bool {
        guard let file, let data = try? JSONEncoder().encode(value) else { return false }
        let files = FileManager.default
        try? files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = file.deletingLastPathComponent().appending(path: ".\(file.lastPathComponent).\(UUID().uuidString)")
        guard files.createFile(atPath: temporary.path(percentEncoded: false), contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
        // On the disk before it takes the old one's place, or a power failure could leave neither.
        if let written = try? FileHandle(forUpdating: temporary) {
            try? written.synchronize()
            try? written.close()
        }
        if rename(temporary.path(percentEncoded: false), file.path(percentEncoded: false)) == 0 { return true }
        try? files.removeItem(at: temporary)
        return false
    }
}
