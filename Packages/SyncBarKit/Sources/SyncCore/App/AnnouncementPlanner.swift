import Foundation
import SyncthingKit

/// One notification. The same `id` replaces an earlier one instead of piling up.
public struct Announcement: Sendable, Equatable, Identifiable {
    public enum Destination: String, Sendable { case panel, failedItems, conflicts, gitHandoff }

    public var id: String
    public var title: String
    public var message: String
    public var destination: Destination
    public var folderID: String?

    public init(id: String, title: String, message: String, destination: Destination = .panel, folderID: String? = nil) {
        self.id = id
        self.title = title
        self.message = message
        self.destination = destination
        self.folderID = folderID
    }
}

/// Decides what is worth interrupting someone for, and when a notification has served its purpose.
///
/// Knows nothing about how notifications work: it is fed snapshots and says what to show and what to take back.
/// It is saved between launches, so a problem isn't announced again every time the app starts.
public struct AnnouncementPlanner: Sendable, Equatable, Codable {
    public struct Plan: Sendable, Equatable {
        public var show: [Announcement] = []
        public var withdraw: [String] = []
        public var isEmpty: Bool { show.isEmpty && withdraw.isEmpty }
    }

    /// Long enough for a disk to be plugged back in, or a server to restart, without anyone hearing about it.
    static let patience: TimeInterval = 20
    static let offlinePatience: TimeInterval = 15 * 60
    /// Something that comes and goes is announced once, not each time.
    static let quietPeriod: TimeInterval = 6 * 3600
    /// Finishing something this big or long is news.
    static let notableBytes: Int64 = 200_000_000
    static let notableTime: TimeInterval = 120

    /// When each announcement was last shown.
    private var shown: [String: Date] = [:]
    /// Announcements whose reason still exists, so they are still on display.
    private var standing: Set<String> = []
    private var conflictsSeen = Date.distantPast

    // Not worth saving: starts over with the app.
    private var pendingSince: [String: Date] = [:]
    private var transfer: (since: Date, bytes: Int64)?

    private enum CodingKeys: CodingKey { case shown, standing, conflictsSeen }

    public init() {}

    public static func == (a: Self, b: Self) -> Bool { a.shown == b.shown && a.standing == b.standing && a.conflictsSeen == b.conflictsSeen }

    /// - Parameter isWatching: the user has the panel or a window open and sees everything anyway. What comes up
    ///   in that time counts as known.
    public mutating func update(_ snapshot: SyncSnapshot, settings: AppSettings.Notifications, isWatching: Bool, now: Date = .now) -> Plan {
        var plan = Plan()
        // Without contact to the daemon nothing is known, not even that a problem is gone. After a restart, it wouldn't
        // be announced again for hours.
        guard ![.checking, .starting, .stopping].contains(snapshot.status) else { return plan }

        let reasons = reasons(in: snapshot, settings)
        let current = Set(reasons.map(\.announcement.id))
        for id in standing.subtracting(current).sorted() where !Self.isGitHandoffKey(id) {
            plan.withdraw.append(id)
            standing.remove(id)
        }
        pendingSince = pendingSince.filter { current.contains($0.key) || Self.isGitHandoffKey($0.key) }

        for reason in reasons where !standing.contains(reason.announcement.id) {
            let since = pendingSince[reason.announcement.id] ?? now
            pendingSince[reason.announcement.id] = since
            guard now.timeIntervalSince(since) >= reason.patience else { continue }
            standing.insert(reason.announcement.id)
            let wasShownLately = shown[reason.announcement.id].map { now.timeIntervalSince($0) < Self.quietPeriod } ?? false
            guard !isWatching, !wasShownLately else { continue }
            shown[reason.announcement.id] = now
            plan.show.append(reason.announcement)
        }
        noteGitHandoffs(snapshot, settings, isWatching: isWatching, now: now, &plan)
        shown = shown.filter { now.timeIntervalSince($0.value) < Self.quietPeriod || standing.contains($0.key) }

        noteConflicts(snapshot, settings, isWatching: isWatching, now: now, &plan)
        noteTransfer(snapshot, settings, isWatching: isWatching, now: now, &plan)
        return plan
    }

    private static func isGitHandoffKey(_ id: String) -> Bool {
        id.hasPrefix("git-handoff:") || id.hasPrefix("git-handoff-item:")
    }

    private static func gitRepoPrefix(folderID: String, path: String) -> String {
        "git-handoff-item:\(folderID)\u{0}\(path)\u{0}"
    }

    private static func gitItemKey(_ status: GitHandoffStatus) -> String {
        let phase = status.phase == .blocked ? "blocked" : "review"
        return gitRepoPrefix(folderID: status.handoff.folderID, path: status.handoff.path) + phase
    }

    /// Track Git Handoff attention per `(repo, phase)` so fixing one repo never masks
    /// a different repo in the same folder, while presenting at most one aggregated
    /// banner per folder and preserving standing notices across transient `.checking` refreshes.
    private mutating func noteGitHandoffs(_ snapshot: SyncSnapshot, _ settings: AppSettings.Notifications,
                                          isWatching: Bool, now: Date, _ plan: inout Plan) {
        guard settings.problems, snapshot.engine.isRunning, snapshot.pause == nil, !snapshot.isMacOffline else {
            for id in standing.sorted() where id.hasPrefix("git-handoff:") {
                plan.withdraw.append(id)
            }
            standing = standing.filter { !Self.isGitHandoffKey($0) }
            pendingSince = pendingSince.filter { !Self.isGitHandoffKey($0.key) }
            return
        }

        let eligible = snapshot.gitHandoffs.filter { status in
            guard snapshot.folder(status.handoff.folderID)?.isPaused != true else { return false }
            guard let server = snapshot.server(status.handoff.serverID), !server.isPaused, server.isConnected else { return false }
            return true
        }
        let checkingPrefixes = Set(eligible.filter { $0.phase == .checking }.map {
            Self.gitRepoPrefix(folderID: $0.handoff.folderID, path: $0.handoff.path)
        })
        let activeItems = eligible.filter { $0.phase == .blocked || $0.phase == .review }
        let currentItemKeys = Set(activeItems.map(Self.gitItemKey))

        func keepTransient(_ key: String) -> Bool {
            currentItemKeys.contains(key) || checkingPrefixes.contains(where: { key.hasPrefix($0) })
        }

        for key in standing.filter({ $0.hasPrefix("git-handoff-item:") }) where !keepTransient(key) {
            standing.remove(key)
        }
        pendingSince = pendingSince.filter { key, _ in
            !key.hasPrefix("git-handoff-item:") || keepTransient(key)
        }

        var foldersToShow = Set<String>()
        for item in activeItems {
            let key = Self.gitItemKey(item)
            guard !standing.contains(key) else { continue }
            let since = pendingSince[key] ?? now
            pendingSince[key] = since
            guard now.timeIntervalSince(since) >= Self.patience else { continue }
            standing.insert(key)
            let wasShownLately = shown[key].map { now.timeIntervalSince($0) < Self.quietPeriod } ?? false
            guard !isWatching, !wasShownLately else { continue }
            shown[key] = now
            foldersToShow.insert(item.handoff.folderID)
        }

        if !foldersToShow.isEmpty {
            let byFolder = Dictionary(grouping: activeItems.filter { standing.contains(Self.gitItemKey($0)) },
                                      by: \.handoff.folderID)
            let orderedFolders = snapshot.folders.map(\.id).filter { foldersToShow.contains($0) }
                + foldersToShow.filter { id in !snapshot.folders.contains { $0.id == id } }.sorted()
            for folderID in orderedFolders {
                let items = byFolder[folderID] ?? []
                guard !items.isEmpty else { continue }
                let folderName = snapshot.folder(folderID)?.name ?? folderID
                let blocked = items.filter { $0.phase == .blocked }
                let review = items.filter { $0.phase == .review }
                let title: String
                let message: String
                if items.count == 1, let item = items.first {
                    let repoName = item.handoff.path.isEmpty ? folderName : item.handoff.path
                    if item.phase == .blocked {
                        title = "Git Handoff blocked in “\(repoName)”"
                    } else if item.reviews.count > 1 {
                        title = "\(item.reviews.count) Git branches need review in “\(repoName)”"
                    } else {
                        title = "Git branch needs review in “\(repoName)”"
                    }
                    message = item.message
                } else {
                    if !blocked.isEmpty && review.isEmpty {
                        title = "\(blocked.count) repositories blocked in \(folderName)"
                    } else if blocked.isEmpty {
                        title = "\(review.count) repositories need branch review in \(folderName)"
                    } else {
                        title = "\(items.count) repositories need attention in \(folderName)"
                    }
                    message = "Open Git Handoff in \(folderName) to review before switching devices."
                }
                let bannerID = "git-handoff:\(folderID)"
                standing.insert(bannerID)
                plan.show.append(Announcement(id: bannerID, title: title, message: message,
                                              destination: .gitHandoff, folderID: folderID))
            }
        }

        for bannerID in standing.sorted() where bannerID.hasPrefix("git-handoff:") {
            let folderID = String(bannerID.dropFirst("git-handoff:".count))
            let folderPrefix = "git-handoff-item:\(folderID)\u{0}"
            if !standing.contains(where: { $0.hasPrefix(folderPrefix) }) {
                standing.remove(bannerID)
                plan.withdraw.append(bannerID)
            }
        }
    }

    private struct Reason {
        var announcement: Announcement
        var patience: TimeInterval
    }

    private func reasons(in snapshot: SyncSnapshot, _ settings: AppSettings.Notifications) -> [Reason] {
        var reasons: [Reason] = []
        if settings.problems {
            if case .engineFailed(let failure) = snapshot.status {
                reasons.append(Reason(announcement: Announcement(id: "engine", title: failure.headline, message: failure.explanation), patience: Self.patience))
            }
            for problem in snapshot.importantProblems {
                let destination: Announcement.Destination = if case .filesFailed = problem { .failedItems } else { .panel }
                reasons.append(Reason(announcement: Announcement(id: problem.id, title: problem.title, message: problem.message, destination: destination), patience: Self.patience))
            }
        }
        if settings.serverOffline, snapshot.engine.isRunning, snapshot.pause == nil, !snapshot.isMacOffline {
            for server in snapshot.servers where server.pendingItems > 0 {
                // The other reasons are problems someone has to solve, and are announced as such above.
                guard case .offline(let reason) = server.link, reason != .macOffline, !snapshot.importantProblems.contains(where: { $0.id == "unreachable:\(server.id)" }) else { continue }
                let waiting = server.pendingBytes > 0 ? Format.bytes(server.pendingBytes) : server.pendingItems == 1 ? "1 item" : "\(server.pendingItems.formatted()) items"
                reasons.append(Reason(announcement: Announcement(id: "offline:\(server.id)", title: "\(server.name) is offline", message: "\(waiting) will sync when it’s back."), patience: Self.offlinePatience))
            }
        }
        if settings.requests {
            for request in snapshot.requests {
                switch request {
                case .device(let id, let name, _):
                    reasons.append(Reason(announcement: Announcement(id: request.id, title: "“\(name.isEmpty ? id.short : name)” wants to connect", message: "Open SyncBar to allow or ignore it."), patience: 2))
                case .folder(let id, let label, _, let server, _):
                    reasons.append(Reason(announcement: Announcement(id: request.id, title: "\(server) offers “\(label.isEmpty ? id : label)”", message: "Open SyncBar to choose where to keep it."), patience: 2))
                }
            }
        }
        return reasons
    }

    private mutating func noteConflicts(_ snapshot: SyncSnapshot, _ settings: AppSettings.Notifications, isWatching: Bool, now: Date, _ plan: inout Plan) {
        // The first time, there is no telling which of them are old news.
        guard conflictsSeen != .distantPast else {
            conflictsSeen = now
            return
        }
        let new = snapshot.activity.filter { $0.kind == .conflict && $0.time > conflictsSeen }
        guard let latest = new.map(\.time).max() else { return }
        conflictsSeen = latest
        guard settings.conflicts, !isWatching else { return }
        let paths = Set(new.map { ConflictedFile.parse($0.path)?.original ?? $0.path })
        if paths.contains(where: { ConflictedFile.gitDirectory(in: $0) != nil }) {
            let title = paths.allSatisfy { ConflictedFile.gitDirectory(in: $0) != nil } ? "Git data needs attention" : "Sync conflicts include Git data"
            plan.show.append(Announcement(id: "conflicts", title: title, message: "Pause sync and back up each repository before reviewing Git files.", destination: .conflicts))
            return
        }
        let names = paths.map { ($0 as NSString).lastPathComponent }
        let title = names.count == 1 ? "“\(names[0])” was changed in two places" : "\(names.count.formatted()) files were changed in two places"
        plan.show.append(Announcement(id: "conflicts", title: title, message: "Review the available copies. You can keep both under different names.", destination: .conflicts))
    }

    private mutating func noteTransfer(_ snapshot: SyncSnapshot, _ settings: AppSettings.Notifications, isWatching: Bool, now: Date, _ plan: inout Plan) {
        switch snapshot.status {
        case .syncing:
            let started = transfer?.since ?? now
            transfer = (started, max(transfer?.bytes ?? 0, snapshot.transfer.bytesRemaining))
            if transfer?.since == now { plan.withdraw.append("finished") }
        case .upToDate:
            guard let done = transfer else { return }
            transfer = nil
            guard settings.finished, !isWatching, done.bytes >= Self.notableBytes || now.timeIntervalSince(done.since) >= Self.notableTime else { return }
            plan.show.append(Announcement(id: "finished", title: "Everything is up to date", message: done.bytes > 0 ? "\(Format.bytes(done.bytes)) synced." : ""))
        case .scanning, .connecting, .serverOffline, .macOffline, .paused, .starting: break // An interruption, not the end.
        default: transfer = nil
        }
    }
}
