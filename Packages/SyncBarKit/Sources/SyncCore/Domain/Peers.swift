import Foundation
import SyncthingKit

public struct ThisDevice: Sendable, Equatable {
    public var id: DeviceID
    public var name: String
    public init(id: DeviceID, name: String) {
        self.id = id
        self.name = name
    }
}

/// A remote device. For most people there is exactly one, and it is a server.
public struct Server: Sendable, Equatable, Identifiable {
    public var id: DeviceID
    public var name: String
    public var link: Link
    /// How to reach it; `dynamic` means "ask discovery".
    public var addresses: [String]
    public var clientVersion: String?
    public var lastSeen: Date?
    /// Bytes, items and deletions the server still has to receive from us.
    public var pendingBytes: Int64
    public var pendingItems: Int
    /// Share of all shared data the server already has, 0…1.
    public var completion: Double
    public var downloadRate: Double
    public var uploadRate: Double
    public var limits: SpeedLimits
    public var acceptsFoldersAutomatically: Bool
    public var isIntroducer: Bool
    public var compression: String
    /// Only ever gets encrypted data: file contents and names are scrambled on this Mac before they are
    /// sent, and the server can't read them. For machines someone else has access to, such as a rented VPS.
    public var isUntrusted: Bool
    /// SyncBar can log in to it over SSH, and so can tell how busy it is.
    public var hasLogin: Bool

    public enum Link: Sendable, Equatable {
        case connected(Connection)
        /// Not connected yet, but it is too early to call it offline (just started, just woke up).
        case connecting
        case offline(OfflineReason)
        case paused
    }

    public struct Connection: Sendable, Equatable {
        public enum Transport: String, Sendable { case tcp, quic, relay }
        public var transport: Transport
        public var isLocal: Bool
        public var address: String
        public var since: Date?
        public init(transport: Transport, isLocal: Bool, address: String, since: Date?) {
            self.transport = transport
            self.isLocal = isLocal
            self.address = address
            self.since = since
        }
    }

    public init(id: DeviceID, name: String, link: Link, addresses: [String] = ["dynamic"], clientVersion: String? = nil, lastSeen: Date? = nil,
                pendingBytes: Int64 = 0, pendingItems: Int = 0, completion: Double = 1, downloadRate: Double = 0, uploadRate: Double = 0,
                limits: SpeedLimits = .init(), acceptsFoldersAutomatically: Bool = false, isIntroducer: Bool = false, compression: String = "always",
                isUntrusted: Bool = false, hasLogin: Bool = false) {
        self.id = id
        self.name = name
        self.link = link
        self.addresses = addresses
        self.clientVersion = clientVersion
        self.lastSeen = lastSeen
        self.pendingBytes = pendingBytes
        self.pendingItems = pendingItems
        self.completion = completion
        self.downloadRate = downloadRate
        self.uploadRate = uploadRate
        self.limits = limits
        self.acceptsFoldersAutomatically = acceptsFoldersAutomatically
        self.isIntroducer = isIntroducer
        self.compression = compression
        self.isUntrusted = isUntrusted
        self.hasLogin = hasLogin
    }

    public var isConnected: Bool { if case .connected = link { true } else { false } }
    public var isPaused: Bool { link == .paused }
}

/// Why a server can't be reached, worked out from Syncthing's own dial errors.
public enum OfflineReason: Sendable, Equatable {
    case unknown
    /// This Mac has no network at all.
    case macOffline
    /// The server answers, but it hasn't added this Mac's device ID yet, or has paused it.
    case notAccepted
    /// The server answers, but it still counts on a connection that is long dead, and so can't make use of a new one.
    /// That's what happens when this Mac changes networks.
    case staleConnection
    /// The host is up, but nothing listens on Syncthing's port.
    case connectionRefused(port: Int)
    /// No answer: switched off, or a firewall drops the packets.
    case noResponse(port: Int)
    case hostNotFound(String)
    /// macOS may be blocking local network access, or the host is on another network.
    case noRoute
    /// The machine at that address identifies as a different device.
    case wrongDevice
    /// Only discovery is configured and it hasn't found the server.
    case notDiscovered
    /// Both sides disagree about a folder's encryption, so the connection is dropped every time.
    case encryptionMismatch
}

/// A folder as the server that has it sees it. This Mac doesn't have to know about it.
public struct ServerFolder: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    /// Where it is on the server, with `~` for the home folder there.
    public var path: String
    public var isEncrypted: Bool
    public init(id: String, name: String, path: String, isEncrypted: Bool = false) {
        self.id = id
        self.name = name
        self.path = path
        self.isEncrypted = isEncrypted
    }

    /// The same as if the server had offered it by itself.
    public func offer(from server: Server) -> IncomingRequest {
        .folder(id: id, label: name, from: server.id, serverName: server.name, isEncrypted: isEncrypted)
    }
}

/// Two servers that share at least one folder with this Mac. When they also know each other, they keep
/// each other up to date while this Mac is asleep.
public struct ServerLink: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Equatable {
        /// They are connected and share every folder they have in common with this Mac.
        case connected
        /// Set up, but not connected at the moment.
        case disconnected
        /// This one doesn't know the other yet. Its owner has to add it there, as this app can't log in to it.
        case notApproved(by: DeviceID)
        /// They are connected, but this one doesn't take part in these folders with the other yet.
        case notShared(by: DeviceID, folders: [String])
        /// They don't sync these folders with each other. Names, not IDs.
        case incomplete(folders: [String])
        /// Couldn't look: neither server can be reached over SSH without asking for something.
        case unknown
    }

    public var first: DeviceID
    public var second: DeviceID
    public var state: State
    public var id: String { [first.rawValue, second.rawValue].sorted().joined(separator: "+") }
    public func other(than server: DeviceID) -> DeviceID { server == first ? second : first }
    public init(_ first: DeviceID, _ second: DeviceID, state: State) {
        self.first = first
        self.second = second
        self.state = state
    }
}
