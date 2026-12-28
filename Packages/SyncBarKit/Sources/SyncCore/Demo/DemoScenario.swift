import Foundation
import SyncthingKit

/// Hand-made states for previews, screenshots and tests. Launch the app with `--demo <name>` to see one.
public enum DemoScenario: String, CaseIterable, Sendable {
    case upToDate, syncing, uploading, scanning, connecting
    case paused, pausedOnBattery
    case serverOffline, waitingForApproval, macOffline, stalled
    case problems, requests
    case notInstalled, noServer, noFolders
    case stopped, starting, blocked, portInUse
    case manyFolders
    /// This Mac, an own server and an untrusted one that only holds encrypted copies.
    case mesh

    static let macID = DeviceID(trusted: "MITNKHL-BCM2FTB-WXW4FDD-NG3UM47-CD2M5BX-YA3HIZY-HQIUZOC-UG42OAS")
    static let serverID = DeviceID(trusted: "CLV65TA-PYDGGLZ-BRDZTLS-7HNV3XI-EUNPCL4-7Y22BTZ-GUBL2NC-XEQ2SAR")
    static let laptopID = DeviceID(trusted: "N25L3X7-TTOZDR4-3FJ3XD6-EY4HAD5-ESM5ZRE-H6ISC3D-WISSYF5-OPLTEQY")
    static let cloudID = laptopID

    public func snapshot(now: Date = .now) -> SyncSnapshot {
        var s = SyncSnapshot()
        s.engine.phase = .running
        s.engine.version = "v2.2.0"
        s.engine.startedAt = now.addingTimeInterval(-3.2 * 86_400)
        s.engine.memory = 92_000_000
        s.engine.webInterface = URL(string: "http://127.0.0.1:8384")
        s.engine.home = URL(filePath: NSHomeDirectory() + "/Library/Application Support/Syncthing")
        s.engine.binary = URL(filePath: NSHomeDirectory() + "/Library/Application Support/SyncBar/Engine/syncthing")
        s.engine.logFile = URL(filePath: NSHomeDirectory() + "/Library/Logs/SyncBar/syncthing.log")
        s.engine.update = .upToDate(checkedAt: now.addingTimeInterval(-5400))
        s.options = EngineOptions()
        s.thisDevice = ThisDevice(id: Self.macID, name: "MacBook Pro")
        s.trafficToday = TrafficDay(day: "today", download: 1_240_000_000, upload: 318_000_000)

        let direct = Server.Connection(transport: .quic, isLocal: false, address: "203.0.113.5:22000", since: now.addingTimeInterval(-5 * 3600))
        s.servers = [Server(id: Self.serverID, name: "homeserver", link: .connected(direct), addresses: ["tcp://203.0.113.5:22000", "quic://203.0.113.5:22000", "dynamic"],
                            clientVersion: "v2.2.0", lastSeen: now, acceptsFoldersAutomatically: false, hasLogin: true)]
        s.folders = [
            Self.folder("documents", "Documents", "~/Documents", bytes: 4_120_000_000, files: 8_412, scanned: now.addingTimeInterval(-900), changed: ("Budget 2027.numbers", now.addingTimeInterval(-300))),
            Self.folder("projects", "Projects", "~/Projects", bytes: 7_860_000_000, files: 61_204, scanned: now.addingTimeInterval(-1300), changed: ("README.md", now.addingTimeInterval(-2400))),
            Self.folder("photos", "Photos Export", "~/Pictures/Export", bytes: 48_300_000_000, files: 11_930, scanned: now.addingTimeInterval(-3000), changed: ("IMG_4821.heic", now.addingTimeInterval(-86_400))),
        ]
        s.activity = Self.activity(now: now)
        s.transfer.history = Self.quietHistory(now: now)

        switch self {
        case .upToDate:
            s.gitAutomation["projects"] = GitHandoffAutomation()
            s.gitAutomation["projects"]?.isEnabled = true
            s.gitAutomation["projects"]?.createsCheckouts = true
            let checkouts = [
                ("analytics", "e56b082a"), ("apps/desktop", "cb52a237"), ("apps/mobile", "071b4102"), ("apps/web", "c9228e7a"),
                ("cli", ""), ("design/icons", "852da82b"), ("design/system", "f2b4a7c9"), ("docs", "600a82af"),
                ("infrastructure", "2fbdc221"), ("jobs", "18bacd43"), ("library", "cb705d4e"), ("services/api", "ee7080ae"),
                ("services/auth", "ac2767fe"), ("services/search", "9413c5d2"), ("tools", "ba04b83b"), ("website", "d3a7197f"),
            ]
            s.gitHandoffs = checkouts.map { path, commit in
                let branch = ["apps/desktop": "feature/sidebar", "apps/mobile": "release/2.0", "library": "develop"][path] ?? "main"
                return .demo(GitHandoff(folderID: "projects", serverID: Self.serverID, path: path), branch: branch, commit: commit, now: now)
            }
        case .syncing: Self.addTransfer(to: &s, now: now, downloading: true)
        case .uploading: Self.addTransfer(to: &s, now: now, downloading: false)
        case .scanning:
            s.folders[1].state = .scanning(progress: 0.62)
        case .connecting:
            s.servers[0].link = .connecting
        case .paused:
            s.pause = PauseState(reason: .user, until: now.addingTimeInterval(2700))
            s.servers[0].link = .paused
        case .pausedOnBattery:
            s.pause = PauseState(reason: .battery)
            s.servers[0].link = .paused
        case .serverOffline:
            s.servers[0].link = .offline(.noResponse(port: 22000))
            s.servers[0].lastSeen = now.addingTimeInterval(-7200)
            s.servers[0].pendingBytes = 14_200_000
            s.servers[0].pendingItems = 3
            s.folders[0].outgoingBytes = 14_200_000
            s.folders[0].outgoingItems = 3
            s.problems = [.serverUnreachable(Self.serverID, name: "homeserver", .noResponse(port: 22000), lastSeen: s.servers[0].lastSeen)]
        case .waitingForApproval:
            s.servers[0].link = .offline(.notAccepted)
            s.servers[0].lastSeen = nil
            s.problems = [.serverUnreachable(Self.serverID, name: "homeserver", .notAccepted, lastSeen: nil)]
        case .macOffline:
            s.isMacOffline = true
            s.servers[0].link = .offline(.macOffline)
            s.servers[0].lastSeen = now.addingTimeInterval(-600)
        case .stalled:
            s.servers[0].pendingItems = 3
            s.servers[0].pendingBytes = 14_200_000
            s.problems = [.itemsNotTaken(folderID: "documents", name: "Documents", serverID: Self.serverID, serverName: "homeserver", count: 3, isEncrypted: false)]
        case .problems:
            s.gitAutomation["projects"] = GitHandoffAutomation()
            s.gitAutomation["projects"]?.isEnabled = true
            s.gitAutomation["projects"]?.skipped = ["api": "Resolve the Git conflicts in Activity and check again.",
                                                      "site": "Resolve the Git conflicts in Activity and check again."]
            s.gitAutomation["projects"]?.excluded = ["archive"]
            for (index, path) in ["api/.git/refs/stash", "api/.git/objects/ab/1234", "site/.git/logs/refs/remotes/origin/main"].enumerated() {
                s.activity.append(ActivityItem(id: "git-\(index)", time: now.addingTimeInterval(-50_000), folderID: "projects", folderName: "Projects",
                                               path: "\(path).sync-conflict-20261225-101500-CLV65TA", direction: .incoming, kind: .conflict))
            }
            s.folders[2].state = .failed(.blockedByMacOS)
            s.folders[1].failedItems = 3
            s.problems = [
                .folderFailed(id: "photos", name: "Photos Export", path: s.folders[2].path, .blockedByMacOS),
                .filesFailed(folderID: "projects", name: "Projects", count: 3, sample: "A file with the same name but different capitalization already exists."),
            ]
        case .requests:
            s.requests = [.folder(id: "x7kfq-m2vpl", label: "Shared Music", from: Self.serverID, serverName: "homeserver", isEncrypted: false),
                          .device(Self.laptopID, name: "work-laptop", address: "192.168.1.23:22000")]
        case .notInstalled:
            let engine = s.engine
            s = SyncSnapshot()
            s.engine.home = engine.home
            s.engine.phase = .notInstalled
        case .noServer:
            s.servers = []
            s.folders = []
            s.activity = []
        case .noFolders:
            s.folders = []
            s.activity = []
        case .stopped: s.goOffline(.stopped)
        case .starting: s.goOffline(.starting)
        case .blocked: s.goOffline(.failed(.blockedInSystemSettings))
        case .portInUse: s.goOffline(.failed(.portInUse(8384)))
        case .manyFolders:
            Self.addTransfer(to: &s, now: now, downloading: true)
            for (index, name) in ["Music", "Client Work", "Recordings", "Archive 2019–2024 with a rather long folder name", "Notes", "Design Assets", "Backups"].enumerated() {
                s.folders.append(Self.folder("extra\(index)", name, "~/\(name)", bytes: Int64(index + 1) * 1_730_000_000, files: (index + 1) * 812, scanned: now, changed: nil))
            }
            s.folders[4].isPaused = true
            s.folders[4].state = .paused
            s.servers.append(Server(id: Self.laptopID, name: "work-laptop", link: .offline(.unknown), clientVersion: "v2.1.7", lastSeen: now.addingTimeInterval(-50_000)))
        case .mesh:
            let cloud = Server.Connection(transport: .tcp, isLocal: false, address: "198.51.100.24:22000", since: now.addingTimeInterval(-2 * 3600))
            s.servers.append(Server(id: Self.cloudID, name: "cloud-vps", link: .connected(cloud), addresses: ["tcp://198.51.100.24:22000", "dynamic"], clientVersion: "v2.2.0",
                                    lastSeen: now, pendingBytes: 212_000_000, pendingItems: 6, completion: 0.982, uploadRate: 9_400_000, isUntrusted: true, hasLogin: true))
            for index in s.folders.indices.prefix(2) {
                s.folders[index].sharedWith.append(Self.cloudID)
                s.folders[index].encryptedFor = [Self.cloudID]
            }
            s.folders[0].state = .upToDate
            s.folders[0].outgoingBytes = 212_000_000
            s.folders[0].outgoingItems = 6
            s.transfer.uploadRate = 9_400_000
            s.transfer.history = (0..<120).map { index in
                let t = Double(index)
                let ramp = min(1, max(0, (t - 70) / 15))
                return RateSample(time: now.addingTimeInterval(t - 119), download: 0, upload: ramp * (9.4e6 + 1.2e6 * sin(t / 5)))
            }
            s.transfer.uploadRemaining = 212_000_000
            s.transfer.itemsRemaining = 6
            s.transfer.progress = 0.61
            s.transfer.timeRemaining = 23
        }
        s.status = s.resolvedStatus()
        return s
    }

    private static func folder(_ id: String, _ label: String, _ path: String, bytes: Int64, files: Int, scanned: Date, changed: (String, Date)?) -> Folder {
        Folder(id: id, label: label, path: (path as NSString).expandingTildeInPath, totalBytes: bytes, totalFiles: files, lastScan: scanned,
               lastChange: changed.map { .init(name: $0.0, at: $0.1, wasDeleted: false) }, sharedWith: [serverID])
    }

    private static func addTransfer(to s: inout SyncSnapshot, now: Date, downloading: Bool) {
        let left: Int64 = 1_180_000_000
        s.transfer.history = (0..<120).map { index in
            let t = Double(index)
            // Ramps up, wobbles, dips once: what a real transfer looks like.
            let ramp = min(1, max(0, (t - 14) / 22))
            let main = ramp * (15.5e6 + 3.1e6 * sin(t / 6.1) + 1.7e6 * sin(t / 2.3)) * (t > 78 && t < 86 ? 0.42 : 1)
            let side = ramp * (1.05e6 + 0.5e6 * sin(t / 4.4 + 1))
            return RateSample(time: now.addingTimeInterval(t - 119), download: downloading ? main : side, upload: downloading ? side : main)
        }
        s.transfer.downloadRate = s.transfer.history.last?.download ?? 0
        s.transfer.uploadRate = s.transfer.history.last?.upload ?? 0
        s.transfer.downloadRemaining = downloading ? left : 0
        s.transfer.uploadRemaining = downloading ? 0 : left
        s.transfer.itemsRemaining = 214
        s.transfer.progress = 0.43
        s.transfer.timeRemaining = 74
        s.transfer.activeFiles = downloading ? [
            FileTransfer(folderID: "photos", path: "2026/Road Trip/DJI_0142.mov", bytesDone: 412_000_000, bytesTotal: 890_000_000),
            FileTransfer(folderID: "photos", path: "2026/Road Trip/IMG_4822.heic", bytesDone: 2_100_000, bytesTotal: 3_400_000),
        ] : []
        s.folders[2].state = .syncing
        if downloading {
            s.folders[2].neededBytes = left
            s.folders[2].neededItems = 214
        } else {
            s.folders[2].outgoingBytes = left
            s.folders[2].outgoingItems = 214
            s.servers[0].pendingBytes = left
            s.servers[0].pendingItems = 214
            s.servers[0].completion = 0.976
        }
        s.servers[0].downloadRate = s.transfer.downloadRate
        s.servers[0].uploadRate = s.transfer.uploadRate
    }

    private static func quietHistory(now: Date) -> [RateSample] {
        (0..<120).map { RateSample(time: now.addingTimeInterval(Double($0) - 119), download: 0, upload: 0) }
    }

    private static func activity(now: Date) -> [ActivityItem] {
        func item(_ n: Int, _ ago: TimeInterval, _ folder: String, _ name: String, _ path: String, _ direction: ActivityItem.Direction, _ kind: ActivityItem.Kind = .changed, message: String? = nil) -> ActivityItem {
            ActivityItem(id: "demo-\(n)", time: now.addingTimeInterval(-ago), folderID: folder, folderName: name, path: path, direction: direction, kind: kind,
                         device: direction == .incoming ? "homeserver" : "MacBook Pro", message: message)
        }
        return [
            item(1, 24, "documents", "Documents", "Finance/Budget 2027.numbers", .outgoing),
            item(2, 310, "projects", "Projects", "site/src/components/Header.tsx", .incoming),
            item(3, 1_290, "projects", "Projects", "site/src/legacy/old-header.tsx", .incoming, .deleted),
            item(4, 2_400, "projects", "Projects", "README.md", .outgoing),
            item(5, 5_100, "documents", "Documents", "Contracts/Lease.pdf", .incoming),
            item(6, 9_800, "documents", "Documents", "Notes/Ideas.sync-conflict-20261225-101500-CLV65TA.md", .incoming, .conflict),
            item(7, 12_000, "photos", "Photos Export", "2026/IMG_4821.heic", .outgoing),
            item(8, 40_000, "projects", "Projects", "api/migrations/0042_add_index.sql", .incoming),
        ]
    }
}

extension SyncSnapshot {
    fileprivate mutating func goOffline(_ phase: EnginePhase) {
        engine.phase = phase
        engine.startedAt = nil
        engine.memory = nil
        for index in servers.indices { servers[index].link = .offline(.unknown) }
        for index in folders.indices { folders[index].state = .unknown }
        transfer = TransferSummary()
    }
}
