import Foundation

// Wire models. Everything decodes leniently: a key that disappears in a future Syncthing release
// must degrade one value, never take down the whole status display.

extension KeyedDecodingContainer {
    func value<T: Decodable>(_ key: Key, _ fallback: @autoclosure () -> T) throws -> T {
        try decodeIfPresent(T.self, forKey: key) ?? fallback()
    }
}

// MARK: - System

public struct DiscoveredDevice: Decodable, Sendable, Equatable {
    public var addresses: [String]?
}

public struct SystemStatus: Decodable, Sendable, Equatable {
    public struct Probe: Decodable, Sendable, Equatable {
        @OptionalDate public var when: Date?
        public var error: String?
    }

    public var myID: DeviceID
    @OptionalDate public var startTime: Date?
    public var uptime: Int
    /// Bytes obtained from the OS by the daemon.
    public var sys: Int64
    public var guiAddressUsed: String
    public var tilde: String
    /// Current version of the anonymous usage report, needed to say yes to it.
    public var urVersionMax: Int
    /// Last dial attempt per address. Entries for removed addresses linger, so filter by the device's
    /// current addresses before showing any of these.
    public var lastDialStatus: [String: Probe]
    public var connectionServiceStatus: [String: Probe]
    public var discoveryStatus: [String: Probe]

    private enum CodingKeys: String, CodingKey {
        case myID, startTime, uptime, sys, guiAddressUsed, tilde, urVersionMax, lastDialStatus, connectionServiceStatus, discoveryStatus
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        myID = try c.decode(DeviceID.self, forKey: .myID)
        _startTime = try c.decode(OptionalDate.self, forKey: .startTime)
        uptime = try c.value(.uptime, 0)
        sys = try c.value(.sys, 0)
        guiAddressUsed = try c.value(.guiAddressUsed, "")
        tilde = try c.value(.tilde, NSHomeDirectory())
        urVersionMax = try c.value(.urVersionMax, 3)
        lastDialStatus = try c.value(.lastDialStatus, [:])
        connectionServiceStatus = try c.value(.connectionServiceStatus, [:])
        discoveryStatus = try c.value(.discoveryStatus, [:])
    }
}

public struct SystemVersion: Decodable, Sendable, Equatable {
    public var version: String
    public var longVersion: String
    public var os: String
    public var arch: String

    public init(version: String, longVersion: String = "", os: String = "", arch: String = "") {
        self.version = version
        self.longVersion = longVersion
        self.os = os
        self.arch = arch
    }
}

public struct UpgradeInfo: Decodable, Sendable, Equatable {
    public var latest: String
    public var running: String
    public var newer: Bool
    public var majorNewer: Bool

    private enum CodingKeys: String, CodingKey { case latest, running, newer, majorNewer }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        latest = try c.value(.latest, "")
        running = try c.value(.running, "")
        newer = try c.value(.newer, false)
        majorNewer = try c.value(.majorNewer, false)
    }
}

public struct LogEntry: Decodable, Sendable, Equatable {
    @OptionalDate public var when: Date?
    public var message: String
    public var level: String

    private enum CodingKeys: String, CodingKey { case when, message, level }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        _when = try c.decode(OptionalDate.self, forKey: .when)
        message = try c.value(.message, "")
        // v1 sent a number here, v2 sends "INF" / "WRN" / "ERR".
        level = (try? c.decodeIfPresent(String.self, forKey: .level)) ?? ""
    }
}

// MARK: - Connections

public struct ConnectionInfo: Decodable, Sendable, Equatable {
    public var connected: Bool
    public var paused: Bool
    public var address: String
    /// `tcp-client`, `tcp-server`, `quic-client`, `quic-server`, `relay-client`, `relay-server`.
    public var type: String
    public var isLocal: Bool
    public var crypto: String
    public var clientVersion: String
    public var inBytesTotal: Int64
    public var outBytesTotal: Int64
    @OptionalDate public var startedAt: Date?

    private enum CodingKeys: String, CodingKey {
        case connected, paused, address, type, isLocal, crypto, clientVersion, inBytesTotal, outBytesTotal, startedAt
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        connected = try c.value(.connected, false)
        paused = try c.value(.paused, false)
        address = try c.value(.address, "")
        type = try c.value(.type, "")
        isLocal = try c.value(.isLocal, false)
        crypto = try c.value(.crypto, "")
        clientVersion = try c.value(.clientVersion, "")
        inBytesTotal = try c.value(.inBytesTotal, 0)
        outBytesTotal = try c.value(.outBytesTotal, 0)
        _startedAt = try c.decode(OptionalDate.self, forKey: .startedAt)
    }
}

public struct Connections: Decodable, Sendable, Equatable {
    public struct Total: Decodable, Sendable, Equatable {
        public var inBytesTotal: Int64
        public var outBytesTotal: Int64
    }
    public var connections: [String: ConnectionInfo]
    public var total: Total
}

// MARK: - Statistics

public struct DeviceStatistics: Decodable, Sendable, Equatable {
    @OptionalDate public var lastSeen: Date?
    public var lastConnectionDurationS: Double?
}

public struct FolderStatistics: Decodable, Sendable, Equatable {
    public struct LastFile: Decodable, Sendable, Equatable {
        @OptionalDate public var at: Date?
        public var filename: String
        public var deleted: Bool
    }
    public var lastFile: LastFile?
    @OptionalDate public var lastScan: Date?
}

// MARK: - Folder status

public struct FolderStatus: Decodable, Sendable, Equatable {
    /// Empty for a paused folder, in which case every count below is zero as well.
    public var state: String
    @OptionalDate public var stateChanged: Date?
    public var error: String
    public var watchError: String
    /// Items that failed to scan or pull. Details come from `folderErrors`.
    public var errors: Int
    public var globalFiles, globalDirectories, globalDeleted: Int
    public var globalBytes: Int64
    public var localFiles: Int
    public var localBytes: Int64
    public var needFiles, needDirectories, needSymlinks, needDeletes: Int
    public var needBytes: Int64
    public var inSyncBytes: Int64
    public var receiveOnlyTotalItems: Int
    public var ignorePatterns: Bool
    public var sequence: Int64

    public var needItems: Int { needFiles + needDirectories + needSymlinks }

    private enum CodingKeys: String, CodingKey {
        case state, stateChanged, error, watchError, errors, pullErrors
        case globalFiles, globalDirectories, globalDeleted, globalBytes, localFiles, localBytes
        case needFiles, needDirectories, needSymlinks, needDeletes, needBytes, inSyncBytes
        case receiveOnlyTotalItems, ignorePatterns, sequence
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.value(.state, "")
        _stateChanged = try c.decode(OptionalDate.self, forKey: .stateChanged)
        error = try c.value(.error, "")
        watchError = try c.value(.watchError, "")
        errors = max(try c.value(.errors, 0), try c.value(.pullErrors, 0))
        globalFiles = try c.value(.globalFiles, 0)
        globalDirectories = try c.value(.globalDirectories, 0)
        globalDeleted = try c.value(.globalDeleted, 0)
        globalBytes = try c.value(.globalBytes, 0)
        localFiles = try c.value(.localFiles, 0)
        localBytes = try c.value(.localBytes, 0)
        needFiles = try c.value(.needFiles, 0)
        needDirectories = try c.value(.needDirectories, 0)
        needSymlinks = try c.value(.needSymlinks, 0)
        needDeletes = try c.value(.needDeletes, 0)
        needBytes = try c.value(.needBytes, 0)
        inSyncBytes = try c.value(.inSyncBytes, 0)
        receiveOnlyTotalItems = try c.value(.receiveOnlyTotalItems, 0)
        ignorePatterns = try c.value(.ignorePatterns, false)
        sequence = try c.value(.sequence, 0)
    }
}

public struct Completion: Decodable, Sendable, Equatable {
    /// 0–100. Frozen while the peer downloads one large file; see `UploadEstimator` in SyncCore.
    public var completion: Double
    public var globalBytes: Int64
    public var globalItems: Int
    public var needBytes: Int64
    public var needItems: Int
    public var needDeletes: Int
    /// `valid`, `unknown` (not connected), `paused` or `notSharing`.
    public var remoteState: String

    private enum CodingKeys: String, CodingKey {
        case completion, globalBytes, globalItems, needBytes, needItems, needDeletes, remoteState
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        completion = try c.value(.completion, 0)
        globalBytes = try c.value(.globalBytes, 0)
        globalItems = try c.value(.globalItems, 0)
        needBytes = try c.value(.needBytes, 0)
        needItems = try c.value(.needItems, 0)
        needDeletes = try c.value(.needDeletes, 0)
        // Old versions don't say. Then there is nothing to go by but the numbers.
        remoteState = try c.value(.remoteState, "valid")
    }
}

public struct FileError: Codable, Sendable, Hashable {
    public var path: String
    public var error: String
    public init(path: String, error: String) {
        self.path = path
        self.error = error
    }
}

public struct FolderErrors: Decodable, Sendable, Equatable {
    public var errors: [FileError]
    private enum CodingKeys: String, CodingKey { case errors }
    public init(from decoder: any Decoder) throws {
        errors = try decoder.container(keyedBy: CodingKeys.self).value(.errors, [])
    }
}

/// One entry of `/rest/db/need` or `/rest/db/remoteneed`.
public struct NeededFile: Decodable, Sendable, Hashable {
    public var name: String
    public var size: Int64
    public var deleted: Bool
    /// `FILE_INFO_TYPE_FILE`, `FILE_INFO_TYPE_DIRECTORY`, `FILE_INFO_TYPE_SYMLINK…`
    public var type: String

    private enum CodingKeys: String, CodingKey { case name, size, deleted, type }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.value(.name, "")
        size = try c.value(.size, 0)
        deleted = try c.value(.deleted, false)
        type = try c.value(.type, "")
    }
}

public struct FolderNeed: Decodable, Sendable, Equatable {
    public var progress: [NeededFile]
    public var queued: [NeededFile]
    public var rest: [NeededFile]
    private enum CodingKeys: String, CodingKey { case progress, queued, rest }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        progress = try c.value(.progress, [])
        queued = try c.value(.queued, [])
        rest = try c.value(.rest, [])
    }
}

public struct RemoteNeed: Decodable, Sendable, Equatable {
    public var files: [NeededFile]
    private enum CodingKeys: String, CodingKey { case files }
    public init(from decoder: any Decoder) throws {
        files = try decoder.container(keyedBy: CodingKeys.self).value(.files, [])
    }
}

/// `/rest/db/browse`
public struct TreeEntry: Decodable, Sendable {
    public var name: String
    public var children: [TreeEntry]?
}

/// `/rest/db/ignores`. A rejected pattern still comes back as HTTP 200 with `error` set, and by then
/// it has been written to disk and has stopped the folder.
public struct IgnoreList: Decodable, Sendable, Equatable {
    public var ignore: [String]
    /// Ordered matchers in effect, including rules from #include files.
    public var expanded: [String]
    public var error: String?
    private enum CodingKeys: String, CodingKey { case ignore, expanded, error }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ignore = try c.value(.ignore, [])
        expanded = try c.value(.expanded, [])
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

// MARK: - Pending introductions

public struct PendingDevice: Decodable, Sendable, Equatable {
    @OptionalDate public var time: Date?
    public var name: String
    public var address: String
    private enum CodingKeys: String, CodingKey { case time, name, address }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        _time = try c.decode(OptionalDate.self, forKey: .time)
        name = try c.value(.name, "")
        address = try c.value(.address, "")
    }
}

public struct PendingFolder: Decodable, Sendable, Equatable {
    public struct Offer: Decodable, Sendable, Equatable {
        @OptionalDate public var time: Date?
        public var label: String
        /// We would hold the encrypted copy.
        public var receiveEncrypted: Bool
        /// The other side holds an encrypted copy, and the folder's password is needed to read it.
        public var remoteEncrypted: Bool
        private enum CodingKeys: String, CodingKey { case time, label, receiveEncrypted, remoteEncrypted }
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            _time = try c.decode(OptionalDate.self, forKey: .time)
            label = try c.value(.label, "")
            receiveEncrypted = try c.value(.receiveEncrypted, false)
            remoteEncrypted = try c.value(.remoteEncrypted, false)
        }
    }
    public var offeredBy: [String: Offer]
}

// MARK: - Configuration (read side; writes go through PATCH with `JSONValue`)

public struct Configuration: Decodable, Sendable, Equatable {
    public var folders: [FolderConfiguration]
    public var devices: [DeviceConfiguration]
    public var options: Options
    public var gui: GUI

    public struct GUI: Decodable, Sendable, Equatable {
        public var enabled: Bool
        public var address: String
        public var useTLS: Bool
        public var user: String
        private enum CodingKeys: String, CodingKey { case enabled, address, useTLS, user }
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try c.value(.enabled, true)
            address = try c.value(.address, "")
            useTLS = try c.value(.useTLS, false)
            user = try c.value(.user, "")
        }
    }

    public struct Options: Decodable, Sendable, Equatable {
        public var listenAddresses: [String]
        public var globalAnnounceEnabled: Bool
        public var localAnnounceEnabled: Bool
        public var relaysEnabled: Bool
        public var natEnabled: Bool
        /// KiB/s; 0 means unlimited.
        public var maxSendKbps: Int
        public var maxRecvKbps: Int
        public var limitBandwidthInLan: Bool
        /// Hours between self-upgrade checks; 0 disables them.
        public var autoUpgradeIntervalH: Int
        public var upgradeToPreReleases: Bool
        /// -1 declined, 0 undecided, >0 accepted report version.
        public var urAccepted: Int
        public var crashReportingEnabled: Bool
        public var startBrowser: Bool
        public var progressUpdateIntervalS: Int

        private enum CodingKeys: String, CodingKey {
            case listenAddresses, globalAnnounceEnabled, localAnnounceEnabled, relaysEnabled, natEnabled, maxSendKbps
            case maxRecvKbps, limitBandwidthInLan, autoUpgradeIntervalH, upgradeToPreReleases, urAccepted
            case crashReportingEnabled, startBrowser, progressUpdateIntervalS
        }
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            listenAddresses = try c.value(.listenAddresses, ["default"])
            globalAnnounceEnabled = try c.value(.globalAnnounceEnabled, true)
            localAnnounceEnabled = try c.value(.localAnnounceEnabled, true)
            relaysEnabled = try c.value(.relaysEnabled, true)
            natEnabled = try c.value(.natEnabled, true)
            maxSendKbps = try c.value(.maxSendKbps, 0)
            maxRecvKbps = try c.value(.maxRecvKbps, 0)
            limitBandwidthInLan = try c.value(.limitBandwidthInLan, false)
            autoUpgradeIntervalH = try c.value(.autoUpgradeIntervalH, 12)
            upgradeToPreReleases = try c.value(.upgradeToPreReleases, false)
            urAccepted = try c.value(.urAccepted, 0)
            crashReportingEnabled = try c.value(.crashReportingEnabled, true)
            startBrowser = try c.value(.startBrowser, true)
            progressUpdateIntervalS = try c.value(.progressUpdateIntervalS, 5)
        }
    }

    private enum CodingKeys: String, CodingKey { case folders, devices, options, gui }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        folders = try c.value(.folders, [])
        devices = try c.value(.devices, [])
        options = try c.decode(Options.self, forKey: .options)
        gui = try c.decode(GUI.self, forKey: .gui)
    }
}

public struct FolderConfiguration: Decodable, Sendable, Equatable, Identifiable {
    public struct Member: Codable, Sendable, Equatable {
        public var deviceID: DeviceID
        public var introducedBy: String
        public var encryptionPassword: String
        private enum CodingKeys: String, CodingKey { case deviceID, introducedBy, encryptionPassword }
        public init(deviceID: DeviceID, introducedBy: String = "", encryptionPassword: String = "") {
            self.deviceID = deviceID
            self.introducedBy = introducedBy
            self.encryptionPassword = encryptionPassword
        }
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            deviceID = try c.decode(DeviceID.self, forKey: .deviceID)
            introducedBy = try c.value(.introducedBy, "")
            encryptionPassword = try c.value(.encryptionPassword, "")
        }
    }
    public struct Size: Codable, Sendable, Equatable {
        public var value: Double
        public var unit: String
        public init(value: Double, unit: String) {
            self.value = value
            self.unit = unit
        }
    }
    public struct Versioning: Codable, Sendable, Equatable {
        /// "", "trashcan", "simple", "staggered" or "external".
        public var type: String
        public var params: [String: String]
        private enum CodingKeys: String, CodingKey { case type, params }
        public init(type: String = "", params: [String: String] = [:]) {
            self.type = type
            self.params = params
        }
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try c.value(.type, "")
            params = try c.value(.params, [:])
        }
    }

    public var id: String
    public var label: String
    public var path: String
    /// `sendreceive`, `sendonly`, `receiveonly` or `receiveencrypted`.
    public var type: String
    public var devices: [Member]
    public var paused: Bool
    public var rescanIntervalS: Int
    public var fsWatcherEnabled: Bool
    public var ignorePerms: Bool
    /// `random`, `alphabetic`, `smallestFirst`, `largestFirst`, `oldestFirst` or `newestFirst`.
    public var order: String
    public var maxConflicts: Int
    public var minDiskFree: Size
    public var versioning: Versioning

    private enum CodingKeys: String, CodingKey {
        case id, label, path, type, devices, paused, rescanIntervalS, fsWatcherEnabled, ignorePerms, order, maxConflicts
        case minDiskFree, versioning
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.value(.label, "")
        path = try c.value(.path, "")
        type = try c.value(.type, "sendreceive")
        devices = try c.value(.devices, [])
        paused = try c.value(.paused, false)
        rescanIntervalS = try c.value(.rescanIntervalS, 3600)
        fsWatcherEnabled = try c.value(.fsWatcherEnabled, true)
        ignorePerms = try c.value(.ignorePerms, false)
        order = try c.value(.order, "random")
        maxConflicts = try c.value(.maxConflicts, 10)
        minDiskFree = try c.value(.minDiskFree, Size(value: 1, unit: "%"))
        versioning = try c.value(.versioning, Versioning())
    }
}

public struct DeviceConfiguration: Decodable, Sendable, Equatable, Identifiable {
    public var deviceID: DeviceID
    public var name: String
    public var addresses: [String]
    public var paused: Bool
    public var autoAcceptFolders: Bool
    public var introducer: Bool
    /// `metadata`, `always` or `never`.
    public var compression: String
    /// KiB/s; 0 means unlimited.
    public var maxSendKbps: Int
    public var maxRecvKbps: Int
    public var untrusted: Bool

    public var id: DeviceID { deviceID }

    private enum CodingKeys: String, CodingKey {
        case deviceID, name, addresses, paused, autoAcceptFolders, introducer, compression, maxSendKbps, maxRecvKbps, untrusted
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceID = try c.decode(DeviceID.self, forKey: .deviceID)
        name = try c.value(.name, "")
        addresses = try c.value(.addresses, ["dynamic"])
        paused = try c.value(.paused, false)
        autoAcceptFolders = try c.value(.autoAcceptFolders, false)
        introducer = try c.value(.introducer, false)
        compression = try c.value(.compression, "metadata")
        maxSendKbps = try c.value(.maxSendKbps, 0)
        maxRecvKbps = try c.value(.maxRecvKbps, 0)
        untrusted = try c.value(.untrusted, false)
    }
}
