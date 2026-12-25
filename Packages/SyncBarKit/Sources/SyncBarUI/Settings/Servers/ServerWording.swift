import SwiftUI
import SyncCore

/// The connection to a server, in words.
struct ConnectionSummary: Equatable {
    var text: String
    var tone: StatusTone
    /// Since when, or when it was last there.
    var detail: String?

    init(_ server: Server, in snapshot: SyncSnapshot, now: Date = .now) {
        let lastSeen = server.lastSeen.map { "Last seen \(Format.ago($0, now: now))" }
        guard snapshot.engine.isRunning else {
            (text, tone, detail) = (snapshot.engine.mayStillSync ? "Status unknown" : "Not connected", .neutral, lastSeen)
            return
        }
        switch server.link {
        case .connected(let connection):
            text = connection.summary
            tone = .good
            detail = connection.since.map { "Since \(Self.moment($0, now: now))" }
        case .connecting: (text, tone, detail) = ("Connecting…", .active, nil)
        case .paused: (text, tone, detail) = ("Paused", .neutral, nil)
        case .offline(.notAccepted): (text, tone, detail) = ("Waiting for approval", .caution, lastSeen)
        case .offline(.staleConnection): (text, tone, detail) = ("Reconnecting…", .active, nil)
        case .offline(.wrongDevice): (text, tone, detail) = ("Different device ID", .caution, lastSeen)
        case .offline(.hostNotFound): (text, tone, detail) = ("Address not found", .caution, lastSeen)
        case .offline(.encryptionMismatch): (text, tone, detail) = ("Encryption doesn’t match", .caution, lastSeen)
        case .offline: (text, tone, detail) = ("Offline", .neutral, lastSeen ?? "Not seen yet")
        }
    }

    /// "3:20 PM" today, "Dec 21, 3:20 PM" before that.
    private static func moment(_ date: Date, now: Date) -> String {
        Calendar.current.isDate(date, inSameDayAs: now)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}

extension Server.Connection {
    var summary: String {
        if transport == .relay { return "Connected through a relay" }
        return isLocal ? "Connected on your network" : "Connected directly"
    }

    var protocolName: String {
        switch transport {
        case .tcp: "TCP"
        case .quic: "QUIC"
        case .relay: "Relay"
        }
    }
}

/// Syncthing writes versions as "v2.2.0".
func versionNumber(_ version: String) -> String { String(version.trimmingPrefix("v")) }
