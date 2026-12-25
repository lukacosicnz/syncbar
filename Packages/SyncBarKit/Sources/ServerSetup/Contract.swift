import Foundation
import SyncthingKit

// The public surface of ServerSetup. SyncCore and the setup UI are written against these types.

/// Where to connect. `destination` is anything `ssh` accepts: an alias from `~/.ssh/config`, a host
/// name, or `user@host`.
public struct SSHTarget: Sendable, Hashable, Codable {
    public var destination: String
    public var port: Int?
    public init(destination: String, port: Int? = nil) {
        self.destination = destination
        self.port = port
    }
}

/// A concrete `Host` entry from the user's ssh configuration, for the suggestions menu.
public struct SSHHost: Sendable, Hashable, Identifiable {
    public var alias: String
    public var hostName: String?
    public var user: String?
    public var id: String { alias }
    public init(alias: String, hostName: String? = nil, user: String? = nil) {
        self.alias = alias
        self.hostName = hostName
        self.user = user
    }
}

public struct ServerSetupRequest: Sendable, Equatable {
    public var target: SSHTarget
    /// This Mac, so the server can trust it and accept its folders.
    public var macID: DeviceID
    public var macName: String
    /// Where folders this Mac shares are created on the server.
    public var baseDirectory: String
    /// The server will only hold encrypted copies. Nothing is installed differently, because encryption
    /// happens on this Mac; it is here so messages can say the right thing.
    public var isUntrusted: Bool
    /// Lets the server connect directly to other servers this Mac shares the same folders with, by marking this
    /// Mac as an "introducer" there. Servers then keep each other up to date while this Mac is asleep.
    public var meetsOtherServers: Bool
    public init(target: SSHTarget, macID: DeviceID, macName: String, baseDirectory: String = "~/Sync", isUntrusted: Bool = false, meetsOtherServers: Bool = true) {
        self.target = target
        self.macID = macID
        self.macName = macName
        self.baseDirectory = baseDirectory
        self.isUntrusted = isUntrusted
        self.meetsOtherServers = meetsOtherServers
    }
}

public enum ServerSetupStep: String, Sendable, CaseIterable {
    /// Log in and look at the system.
    case connect
    /// Download and verify Syncthing, unless the server already has it.
    case install
    /// Create the configuration and register a service that survives logout and reboot.
    case configure
    case start
    /// Add this Mac to the server's trusted devices.
    case pair
}

public enum ServerSetupEvent: Sendable, Equatable {
    case began(ServerSetupStep)
    /// `detail` is a short human sentence such as "Ubuntu 26.04, x86-64".
    case finished(ServerSetupStep, detail: String?)
    case warning(String)
    /// Raw output for the "Show details" disclosure.
    case log(String)
    case completed(ServerSetupResult)
}

public struct ServerSetupResult: Sendable, Equatable {
    public var deviceID: DeviceID
    /// The server's host name.
    public var name: String
    public var syncthingVersion: String
    /// Addresses for this Mac's configuration, best first, e.g. `tcp://203.0.113.5:22000`, `dynamic`.
    public var addresses: [String]
    public var baseDirectory: String
    /// False when the server already ran Syncthing and only the pairing was added.
    public var installedSyncthing: Bool
    public init(deviceID: DeviceID, name: String, syncthingVersion: String, addresses: [String], baseDirectory: String, installedSyncthing: Bool) {
        self.deviceID = deviceID
        self.name = name
        self.syncthingVersion = syncthingVersion
        self.addresses = addresses
        self.baseDirectory = baseDirectory
        self.installedSyncthing = installedSyncthing
    }
}

public enum ServerSetupError: Error, Sendable, Equatable {
    case hostNotFound(String)
    case unreachable(String)
    case loginFailed
    /// The server's key differs from the one remembered: reinstalled server, or someone in the middle.
    case hostKeyChanged
    case hostKeyRejected
    case unsupportedSystem(String)
    case missingTool(String)
    case downloadFailed(String)
    case checksumMismatch
    case notEnoughSpace
    case serviceFailed(String)
    case cancelled
    case failed(step: ServerSetupStep, message: String)
}
