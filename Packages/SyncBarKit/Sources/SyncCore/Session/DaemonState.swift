import Foundation
import Synchronization
import SyncthingKit

/// What the daemon has told us so far, kept in its own vocabulary. A plain value with no I/O, so every
/// transition can be tested by replaying recorded events.
struct DaemonState: Sendable {
    /// Something an event hints at but doesn't contain, to be fetched next.
    enum Refresh: Hashable, Sendable {
        case everything
        case configuration
        case connections
        case pending
        case statistics
        case folder(String)
        case fileErrors(String)
        case overlap(String)
    }

    var status: SystemStatus?
    var version: String?
    var configuration: Configuration?
    var folders: [String: FolderStatus] = [:]
    var scanProgress: [String: Double] = [:]
    var completion: [String: [DeviceID: Completion]] = [:]
    var fileErrors: [String: [FileError]] = [:]
    /// What this Mac still needs after Syncthing has tried everything, per folder.
    private(set) var leftovers: [String: Amount] = [:]
    /// What a server and this Mac are both missing. It has to come from a third device.
    var overlaps: [Delivery: Amount] = [:]
    /// What servers have stopped taking.
    var stuck: [Delivery: Amount] = [:]
    /// What servers with SSH logins said about folders they haven't taken items for.
    var remoteHolds: [Delivery: RemoteHold] = [:]
    /// Stuck deliveries whose first SSH check is still under way.
    var checkingStuck: Set<Delivery> = []
    /// Connected servers that don't take part in a folder so far, and since when. One that accepts folders by itself
    /// does within a second or two. Before that, its answer may cross with the question, and it seems to refuse. One
    /// that leaves it to its owner doesn't say anything.
    private(set) var unanswered: [Delivery: Date] = [:]
    /// Folders that a server has just come back for. Syncthing tries again to get what was missing without it.
    private(set) var returning: Set<String> = []
    /// Folders that are still being set up here. They start out paused, which isn't worth showing.
    var adding: Set<String> = []
    var downloads: [String: [String: SyncthingEvent.FileProgress]] = [:]
    var connections: [String: ConnectionInfo] = [:]
    var discovered: [String: DiscoveredDevice] = [:]
    var deviceStatistics: [String: DeviceStatistics] = [:]
    var folderStatistics: [String: FolderStatistics] = [:]
    var pendingDevices: [String: PendingDevice] = [:]
    var pendingFolders: [String: PendingFolder] = [:]
    var needsRestart = false
    /// What Syncthing said when it last lost a server, until it is connected again.
    var disconnectReasons: [DeviceID: String] = [:]
    /// Servers that greeted us properly on their latest connection. One that doesn't know this Mac hangs up before.
    var welcomed: Set<DeviceID> = []
    /// Devices with at least one connection, going by the events of this run.
    var present: Set<DeviceID> = []
    private var activityLog = ActivityLog()
    /// Newest first.
    var activity: [ActivityItem] {
        get { activityLog.items }
        set { activityLog.items = newValue }
    }
    var newestActivityID: String? { activityLog.newestID }

    static let activityLimit = 2000

    var myID: DeviceID? { status?.myID }
    var peers: [DeviceConfiguration] { configuration?.devices.filter { $0.deviceID != myID } ?? [] }

    /// Names one run of the daemon. Event IDs start over with every run.
    var run: String { status?.startTime.map { String(Int($0.timeIntervalSince1970)) } ?? "0" }

    // MARK: Events

    /// Applies one event and says what else needs fetching because of it.
    /// - Parameter isReplay: true for events that were buffered before we connected. Current state has
    ///   been read separately by then, so only what can't be read any other way is taken from them.
    mutating func apply(_ event: SyncthingEvent, isReplay: Bool = false) -> Set<Refresh> {
        switch event.payload {
        case .localChange(let change): record(change, event, .outgoing)
        case .remoteChange(let change): record(change, event, .incoming)
        case .itemFinished(let folder, let item, let error?):
            let failure = FileError(path: item.path, error: error)
            if !failure.isInterruption, !failure.isUnavailable { recordFailure(folder, item, failure, event) }
        // Syncthing makes several connections with a device and reports each of them, but only the end of the last one. Only
        // on the first one does the server introduce itself.
        case .deviceConnected(let device): if present.insert(device).inserted { welcomed.remove(device) }
        case .deviceDisconnected(let device, _): present.remove(device)
        case .clusterConfig(let device): welcomed.insert(device)
        default: break
        }
        if isReplay { return [] }

        switch event.payload {
        case .folderState(let folder, let state, let error):
            guard folders[folder] != nil else { return [.folder(folder)] }
            let previous = folders[folder]?.state
            folders[folder]?.state = state
            folders[folder]?.error = error ?? ""
            folders[folder]?.stateChanged = event.time
            if state != "scanning" { scanProgress[folder] = nil }
            if state != "syncing" { downloads[folder] = nil }
            // Entering the error state isn't followed by a summary.
            if state == "error" || previous == "error" { return [.folder(folder)] }
            // Items that a scan couldn't read aren't announced by any event. Leaving "syncing" updates "last file".
            // The first look at a folder has also told how big it is, two seconds before the summary does.
            if previous == "scanning" { return [folders[folder]?.globalFiles == 0 ? .folder(folder) : .fileErrors(folder), .statistics] }
            if state == "idle" { return [.statistics] }
        case .folderSummary(let folder, let status):
            folders[folder] = status
            if status.errors == 0 { fileErrors[folder] = nil }
            var refresh: Set<Refresh> = status.errors == 0 ? [] : [.fileErrors(folder)]
            if mayOverlap(folder) { refresh.insert(.overlap(folder)) }
            return refresh
        case .folderCompletion(let folder, let device, let value):
            completion[folder, default: [:]][device] = value
            if mayOverlap(folder) { return [.overlap(folder)] }
        case .folderScanProgress(let folder, let current, let total):
            scanProgress[folder] = total > 0 ? min(1, Double(current) / Double(total)) : nil
        case .folderErrors(let folder, let errors):
            fileErrors[folder] = errors
            folders[folder]?.errors = errors.count
        case .downloadProgress(let progress):
            downloads = progress
        case .deviceConnected(let device):
            // Kept for a moment: with mismatched encryption the connection comes up and is dropped again and
            // again, and the reason would never be on screen.
            if disconnectReasons[device]?.localizedCaseInsensitiveContains("encrypt") != true { disconnectReasons[device] = nil }
            return [.connections, .statistics]
        case .deviceDisconnected(let device, let error):
            disconnectReasons[device] = error
            return [.connections, .statistics]
        case .pendingChanged: return [.pending]
        case .configSaved: return [.configuration]
        case .itemStarted, .itemFinished, .localChange, .remoteChange: break
        case .other(let type):
            switch type {
            case "FolderPaused", "FolderResumed", "DevicePaused", "DeviceResumed", "StartupComplete": return [.configuration, .connections]
            default: break
            }
        case .clusterConfig(let device):
            // That is where a server says which folders it takes part in.
            return Set(configuration?.folders.filter { folder in folder.devices.contains { $0.deviceID == device } }.map { .folder($0.id) } ?? []).union([.connections])
        }
        return []
    }

    /// With a third device, something that a server needs isn't necessarily something this Mac has.
    func mayOverlap(_ folder: String) -> Bool {
        guard let own = folders[folder], own.need.items > 0, let peers = completion[folder], peers.count > 1 else { return false }
        return peers.values.contains { $0.need.items > 0 }
    }

    private mutating func record(_ change: SyncthingEvent.DiskChange, _ event: SyncthingEvent, _ direction: ActivityItem.Direction) {
        let isDirectory = change.type == "dir"
        let isDeletion = change.action == "deleted"
        // A folder "changes" whenever something inside it does.
        if isDirectory, !isDeletion { return }
        let isConflict = !isDeletion && ConflictedFile.parse(change.path) != nil
        let author = change.modifiedBy.flatMap { short in configuration?.devices.first { $0.deviceID.short == short }?.name }
        insert(ActivityItem(id: "\(run)-\(event.id)", time: event.time, folderID: change.folder, folderName: name(ofFolder: change.folder), path: change.path,
                            direction: direction, kind: isDeletion ? .deleted : isConflict ? .conflict : .changed, isDirectory: isDirectory, device: author))
    }

    private mutating func recordFailure(_ folder: String, _ item: SyncthingEvent.ItemInfo, _ error: FileError, _ event: SyncthingEvent) {
        // Failing items are retried every minute or so; one line per item is enough.
        activityLog.removeFailures(folder: folder, path: item.path)
        insert(ActivityItem(id: "\(run)-\(event.id)", time: event.time, folderID: folder, folderName: name(ofFolder: folder), path: item.path, direction: .incoming,
                            kind: .failed, isDirectory: item.type == "dir", message: error.humanReason))
    }

    private mutating func insert(_ item: ActivityItem) { activityLog.insert(item) }

    private func name(ofFolder id: String) -> String {
        let label = configuration?.folders.first { $0.id == id }?.label ?? ""
        return label.isEmpty ? id : label
    }

    /// Whether everyone who shares a folder is connected.
    func isComplete(_ folder: String) -> Bool {
        configuration?.folders.first { $0.id == folder }?.devices.allSatisfy { $0.deviceID == myID || connections[$0.deviceID.rawValue]?.connected == true } ?? true
    }

    /// Whether an item hasn't failed but waits for the device that has it.
    func isWaiting(_ error: FileError, in folder: String) -> Bool { error.isInterruption || error.isUnavailable && (!isComplete(folder) || returning.contains(folder)) }

    /// Call after folders have changed. While Syncthing tries again, which it does every few minutes, it reports no errors.
    mutating func noteLeftovers() {
        for (id, status) in folders {
            if status.need.items == 0 {
                leftovers[id] = nil
            } else if let known = leftovers[id], status.need.items < known.items || status.need.bytes < known.bytes {
                // This time it's getting somewhere.
                leftovers[id] = nil
            } else if status.state == "idle" {
                // After a short interruption, and when the server with the files is back, things go on by themselves.
                let errors = fileErrors[id] ?? []
                let isInterrupted = isComplete(id) && !errors.isEmpty && errors.allSatisfy { $0.isInterruption || $0.isUnavailable && returning.contains(id) }
                leftovers[id] = status.errors > 0 && !isInterrupted ? status.need : nil
            }
        }
        leftovers = leftovers.filter { folders[$0.key] != nil }
    }

    /// How long it may take until Syncthing goes on with a server that has come back.
    private static let returnTime: TimeInterval = 60

    /// Call after folders or connections have changed.
    mutating func noteConnections(at now: Date) {
        returning = Set(movingFolders.filter { _, online in
            online.contains { connections[$0.rawValue]?.startedAt.map { (0..<Self.returnTime).contains(now.timeIntervalSince($0)) } ?? false }
        }.map(\.folder.id))
        var open: [Delivery: Date] = [:]
        for (folder, online) in movingFolders {
            for device in online where completion[folder.id]?[device].map({ ["unknown", "notSharing"].contains($0.remoteState) }) ?? true {
                let delivery = Delivery(folder: folder.id, server: device)
                open[delivery] = unanswered[delivery] ?? now
            }
        }
        unanswered = open
    }

    // MARK: Configuration

    /// Takes over a new configuration, forgets folders that are gone, and says which folders are new or
    /// were just resumed and need a fresh status.
    mutating func adopt(_ new: Configuration) -> Set<Refresh> {
        let known = Dictionary((configuration?.folders ?? []).map { ($0.id, $0) }) { $1 }
        configuration = new
        let ids = Set(new.folders.map(\.id))
        folders = folders.filter { ids.contains($0.key) }
        completion = completion.filter { ids.contains($0.key) }
        fileErrors = fileErrors.filter { ids.contains($0.key) }
        overlaps = overlaps.filter { ids.contains($0.key.folder) }
        noteLeftovers()
        return Set(new.folders.filter { folder in
            let old = known[folder.id]
            return old == nil || old?.paused != folder.paused || old?.path != folder.path || old?.type != folder.type || old?.devices != folder.devices || folders[folder.id] == nil
        }.map { .folder($0.id) })
    }
}

/// Bounded activity log stored oldest-first with O(1) ID deduplication, O(1) amortized in-order append/eviction,
/// and a cached newest-first array so unchanged snapshot ticks don't re-reverse the list.
private struct ActivityLog: Sendable {
    private final class Cache: Sendable {
        let value: Mutex<[ActivityItem]?>
        init(_ initial: [ActivityItem]? = nil) { value = Mutex(initial) }
    }

    /// Valid entries live in `storage[head...]`, oldest first.
    private var storage: [ActivityItem] = []
    private var head = 0
    private var ids: Set<String> = []
    private var cache = Cache([])

    var newestID: String? { storage.count > head ? storage[storage.count - 1].id : nil }

    var items: [ActivityItem] {
        get {
            cache.value.withLock { cached in
                if let cached { return cached }
                let built = Array(storage[head...].reversed())
                cached = built
                return built
            }
        }
        set {
            var seen: Set<String> = []
            var uniqueNewestFirst: [ActivityItem] = []
            uniqueNewestFirst.reserveCapacity(min(newValue.count, DaemonState.activityLimit))
            for item in newValue {
                guard seen.insert(item.id).inserted else { continue }
                uniqueNewestFirst.append(item)
                if uniqueNewestFirst.count == DaemonState.activityLimit { break }
            }
            storage = Array(uniqueNewestFirst.reversed())
            head = 0
            ids = seen
            cache = Cache(uniqueNewestFirst)
        }
    }

    mutating func insert(_ item: ActivityItem) {
        guard !ids.contains(item.id) else { return }
        let count = storage.count - head
        if count >= DaemonState.activityLimit, item.time < storage[head].time { return }
        ids.insert(item.id)
        if count == 0 || item.time >= storage[storage.count - 1].time {
            // Events arrive in order, so this is nearly always an O(1) append.
            storage.append(item)
        } else {
            var pos = storage.count
            while pos > head, storage[pos - 1].time > item.time { pos -= 1 }
            storage.insert(item, at: pos)
        }
        if storage.count - head > DaemonState.activityLimit {
            ids.remove(storage[head].id)
            head += 1
            if head >= DaemonState.activityLimit {
                storage.removeFirst(head)
                head = 0
            }
        }
        cache = Cache()
    }

    mutating func removeFailures(folder: String, path: String) {
        guard storage.count > head else { return }
        var removed = false
        var write = head
        for read in head..<storage.count {
            let item = storage[read]
            if item.kind == .failed && item.folderID == folder && item.path == path {
                ids.remove(item.id)
                removed = true
            } else {
                if write != read { storage[write] = item }
                write += 1
            }
        }
        if removed {
            if write == head {
                storage.removeAll(keepingCapacity: true)
                head = 0
            } else {
                storage.removeLast(storage.count - write)
            }
            cache = Cache()
        }
    }
}
