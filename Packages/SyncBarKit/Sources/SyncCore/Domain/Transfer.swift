import Foundation
import SyncthingKit

public struct RateSample: Sendable, Equatable, Identifiable {
    public var time: Date
    /// Bytes per second.
    public var download: Double
    public var upload: Double
    public var id: Date { time }
    public init(time: Date, download: Double, upload: Double) {
        self.time = time
        self.download = download
        self.upload = upload
    }
}

public struct FileTransfer: Sendable, Equatable, Identifiable {
    public var folderID: String
    public var path: String
    public var bytesDone: Int64
    public var bytesTotal: Int64
    public var id: String { folderID + "\u{0}" + path }
    public var fraction: Double { bytesTotal > 0 ? min(1, Double(bytesDone) / Double(bytesTotal)) : 0 }
    public init(folderID: String, path: String, bytesDone: Int64, bytesTotal: Int64) {
        self.folderID = folderID
        self.path = path
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
    }
}

/// What is moving right now, and how long it will take.
public struct TransferSummary: Sendable, Equatable {
    /// Smoothed bytes per second.
    public var downloadRate = 0.0
    public var uploadRate = 0.0
    /// About two minutes of samples, oldest first.
    public var history: [RateSample] = []
    public var downloadRemaining: Int64 = 0
    public var uploadRemaining: Int64 = 0
    public var itemsRemaining = 0
    /// Progress through the current batch of work (not through the whole folder), 0…1.
    public var progress: Double?
    /// `nil` while there isn't enough data for an honest estimate.
    public var timeRemaining: TimeInterval?
    /// Nothing has moved for a moment, so it's the other side's turn.
    public var isWaiting = false
    /// There is work and a connection, but no data has moved for minutes.
    public var isStalled = false
    public var activeFiles: [FileTransfer] = []

    public init() {}
    public var bytesRemaining: Int64 { downloadRemaining + uploadRemaining }
    public var isActive: Bool { bytesRemaining > 0 || itemsRemaining > 0 }
}

public struct TrafficDay: Sendable, Equatable, Codable, Identifiable {
    /// Local calendar day, `yyyy-MM-dd`.
    public var day: String
    public var download: Int64
    public var upload: Int64
    public var id: String { day }
    public init(day: String, download: Int64, upload: Int64) {
        self.day = day
        self.download = download
        self.upload = upload
    }
}

/// A change to a file, in either direction.
public struct ActivityItem: Sendable, Equatable, Identifiable, Codable {
    public enum Direction: String, Sendable, Codable { case incoming, outgoing }
    public enum Kind: String, Sendable, Codable { case changed, deleted, failed, conflict }

    public var id: String
    public var time: Date
    public var folderID: String
    public var folderName: String
    public var path: String
    public var direction: Direction
    public var kind: Kind
    public var isDirectory: Bool
    /// Name of the device that made the change, if known.
    public var device: String?
    public var message: String?

    public init(id: String, time: Date, folderID: String, folderName: String, path: String, direction: Direction, kind: Kind,
                isDirectory: Bool = false, device: String? = nil, message: String? = nil) {
        self.id = id
        self.time = time
        self.folderID = folderID
        self.folderName = folderName
        self.path = path
        self.direction = direction
        self.kind = kind
        self.isDirectory = isDirectory
        self.device = device
        self.message = message
    }
    public var fileName: String { path.split(separator: "/").last.map(String.init) ?? path }
}

/// Something another device asks for.
public enum IncomingRequest: Sendable, Equatable, Identifiable {
    case device(DeviceID, name: String, address: String)
    /// `isEncrypted`: the server only has an encrypted copy, so accepting takes the folder's password. This is
    /// how a new Mac gets its files back from an untrusted server.
    case folder(id: String, label: String, from: DeviceID, serverName: String, isEncrypted: Bool)

    public var id: String {
        switch self {
        case .device(let device, _, _): "device:\(device)"
        case .folder(let id, _, let device, _, _): Self.id(folder: id, from: device)
        }
    }
    static func id(folder: String, from device: DeviceID) -> String { "folder:\(folder):\(device)" }
    public var isFolder: Bool { if case .folder = self { true } else { false } }
}
