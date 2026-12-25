import Foundation

/// One entry from `/rest/events`.
public struct SyncthingEvent: Decodable, Sendable, Equatable {
    /// Consecutive per subscription. A jump means the daemon's 1000-event buffer overflowed between
    /// two polls and some events are gone for good.
    public var id: Int
    public var time: Date
    public var payload: Payload

    public enum Payload: Sendable, Equatable {
        case folderState(folder: String, to: String, error: String?)
        case folderSummary(folder: String, FolderStatus)
        case folderCompletion(folder: String, device: DeviceID, Completion)
        case folderScanProgress(folder: String, current: Int64, total: Int64)
        case folderErrors(folder: String, [FileError])
        case downloadProgress([String: [String: FileProgress]])
        case itemStarted(folder: String, ItemInfo)
        case itemFinished(folder: String, ItemInfo, error: String?)
        case localChange(DiskChange)
        case remoteChange(DiskChange)
        case deviceConnected(DeviceID)
        case deviceDisconnected(DeviceID, error: String)
        /// The device has accepted the connection and says which folders it shares.
        case clusterConfig(DeviceID)
        case pendingChanged
        case configSaved
        /// Any type this app has no special handling for.
        case other(String)
    }

    public struct FileProgress: Decodable, Sendable, Equatable {
        public var bytesDone: Int64
        public var bytesTotal: Int64
    }
    public struct ItemInfo: Sendable, Equatable {
        public var path: String
        /// `file`, `dir` or `symlink`.
        public var type: String
        /// `update`, `metadata` or `delete`.
        public var action: String
    }
    public struct DiskChange: Decodable, Sendable, Equatable {
        public var folder: String
        public var path: String
        /// `modified` or `deleted`.
        public var action: String
        public var type: String
        /// Short ID of the device that made the change.
        public var modifiedBy: String?
    }

    /// Everything this app subscribes to. The mask is part of the daemon's subscription identity, so
    /// keeping it constant means the daemon goes on buffering for us while the app is closed.
    public static let subscribedTypes = [
        "StateChanged", "FolderSummary", "FolderCompletion", "FolderScanProgress", "FolderErrors", "FolderPaused",
        "FolderResumed", "FolderWatchStateChanged", "DownloadProgress", "ItemFinished", "LocalChangeDetected",
        "RemoteChangeDetected", "DeviceConnected", "DeviceDisconnected", "DevicePaused", "DeviceResumed",
        "PendingDevicesChanged", "PendingFoldersChanged", "ConfigSaved", "ClusterConfigReceived", "StartupComplete",
    ]

    private enum CodingKeys: String, CodingKey { case id, time, type, data }
    private enum DataKeys: String, CodingKey {
        case folder, to, error, summary, device, id, current, total, errors, item, type, action
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        time = WireDate.parse(try c.value(.time, "")) ?? .now
        let type = try c.decode(String.self, forKey: .type)
        // A payload that no longer looks the way we expect is still an event: keep its id moving.
        payload = (try? Self.decodePayload(type, from: c)) ?? .other(type)
    }

    private static func decodePayload(_ type: String, from c: KeyedDecodingContainer<CodingKeys>) throws -> Payload {
        func data() throws -> KeyedDecodingContainer<DataKeys> { try c.nestedContainer(keyedBy: DataKeys.self, forKey: .data) }
        switch type {
        case "StateChanged":
            let d = try data()
            return .folderState(folder: try d.decode(String.self, forKey: .folder), to: try d.decode(String.self, forKey: .to),
                                error: try d.decodeIfPresent(String.self, forKey: .error))
        case "FolderSummary":
            let d = try data()
            return .folderSummary(folder: try d.decode(String.self, forKey: .folder), try d.decode(FolderStatus.self, forKey: .summary))
        case "FolderCompletion":
            let d = try data()
            return .folderCompletion(folder: try d.decode(String.self, forKey: .folder), device: try d.decode(DeviceID.self, forKey: .device),
                                     try c.decode(Completion.self, forKey: .data))
        case "FolderScanProgress":
            let d = try data()
            return .folderScanProgress(folder: try d.decode(String.self, forKey: .folder), current: try d.decode(Int64.self, forKey: .current),
                                       total: try d.decode(Int64.self, forKey: .total))
        case "FolderErrors":
            let d = try data()
            return .folderErrors(folder: try d.decode(String.self, forKey: .folder), try d.value(.errors, []))
        case "DownloadProgress":
            return .downloadProgress(try c.decode([String: [String: FileProgress]].self, forKey: .data))
        case "ItemStarted", "ItemFinished":
            let d = try data()
            let folder = try d.decode(String.self, forKey: .folder)
            let info = ItemInfo(path: try d.decode(String.self, forKey: .item), type: try d.value(.type, "file"), action: try d.value(.action, "update"))
            return type == "ItemStarted" ? .itemStarted(folder: folder, info)
                : .itemFinished(folder: folder, info, error: try d.decodeIfPresent(String.self, forKey: .error))
        case "LocalChangeDetected": return .localChange(try c.decode(DiskChange.self, forKey: .data))
        case "RemoteChangeDetected": return .remoteChange(try c.decode(DiskChange.self, forKey: .data))
        case "DeviceConnected": return .deviceConnected(try data().decode(DeviceID.self, forKey: .id))
        case "DeviceDisconnected":
            let d = try data()
            return .deviceDisconnected(try d.decode(DeviceID.self, forKey: .id), error: try d.value(.error, ""))
        case "ClusterConfigReceived": return .clusterConfig(try data().decode(DeviceID.self, forKey: .device))
        case "PendingDevicesChanged", "PendingFoldersChanged": return .pendingChanged
        case "ConfigSaved": return .configSaved
        default: return .other(type)
        }
    }
}
