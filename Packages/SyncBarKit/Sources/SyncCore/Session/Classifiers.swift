import Foundation
import SyncthingKit

// Syncthing reports faults as English sentences. Everything that depends on their wording is in this
// file, with the original message as the fallback, so a changed sentence costs a hint, not a crash.

extension FolderFailure {
    init(message: String, path: String) {
        let text = message.lowercased()
        if text.contains("operation not permitted") {
            self = .blockedByMacOS
        } else if text.contains("folder marker missing") {
            self = .markerMissing
        } else if text.contains("folder path missing") || text.contains("no such file or directory") {
            let parts = path.split(separator: "/")
            self = .missing(volume: path.hasPrefix("/Volumes/") && parts.count > 1 ? String(parts[1]) : nil)
        } else if text.contains("insufficient space") || text.contains("no space left") {
            self = .diskFull
        } else if text.contains("loading ignores") || text.contains("ignore file") {
            self = .invalidIgnorePattern(Self.humanIgnoreError(message))
        } else if text.contains("permission denied") {
            self = Self.isProtected(path) ? .blockedByMacOS : .noPermission
        } else {
            self = .other(message)
        }
    }

    /// macOS privacy protection covers these even though the Unix permissions look fine.
    static func isProtected(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        ["/Desktop", "/Documents", "/Downloads", "/Library/Mobile Documents", "/Pictures/Photos Library.photoslibrary"].contains { (path + "/").hasPrefix(home + $0 + "/") }
    }

    /// `invalid pattern "[bad" in ignore file: parse error: …` → `“[bad” isn’t a valid pattern.`
    static func humanIgnoreError(_ message: String) -> String {
        guard let match = message.firstMatch(of: /invalid pattern "(.*)" in ignore file/) else { return message }
        return "“\(match.1.replacing("\\\"", with: "\""))” isn’t a valid pattern."
    }
}

extension FileError {
    /// Nobody who's connected has the item.
    var isUnavailable: Bool { error.localizedCaseInsensitiveContains("no connected device has the required version") }
    /// Whoever had the item went away in the middle of it. Syncthing tries again as soon as it's back.
    var isInterruption: Bool { ["connection closed", "read timeout", "peers who had this file went away", "device is paused"].contains(where: error.lowercased().contains) }

    var cause: FailedItem.Cause? {
        let text = error.lowercased()
        if text.contains("operation not permitted") { return .blockedByMacOS }
        if text.contains("permission denied") { return .noPermission }
        if text.contains("insufficient space") || text.contains("no space left") { return .diskFull }
        if text.contains("case conflict") || text.contains("differs from") && text.contains("case") || text.contains("uses different upper or lowercase") { return .sameNameInOtherCase }
        return nil
    }

    func item(in folder: String) -> FailedItem { FailedItem(folderID: folder, path: path, reason: humanReason, cause: cause) }

    /// The reason an item can't sync, in words a person can act on.
    var humanReason: String {
        switch cause {
        case .blockedByMacOS: return "macOS is blocking access to this item."
        case .noPermission: return "Permission denied."
        case .diskFull: return "Not enough free disk space."
        case .sameNameInOtherCase: return "A file with the same name but different capitalization already exists."
        case nil: break
        }
        let text = error.lowercased()
        if isUnavailable { return "No connected device has the latest version of this file." }
        if isInterruption { return "The connection was lost. Syncing tries again shortly." }
        if text.contains("directory has been deleted on a remote device but") || text.contains("directory not empty") {
            return "The server deleted this folder, but it still contains files here that aren’t synced."
        }
        if text.contains("file modified but not rescanned") || text.contains("modified while") { return "The file is changing right now. Syncing tries again shortly." }
        if text.contains("invalid filename") || text.contains("name is invalid") { return "The name contains characters that aren’t allowed here." }
        if text.contains("resource busy") || text.contains("text file busy") { return "Another program is using the file." }
        if text.contains("file name too long") { return "The name is too long for this disk." }
        // Drop the pipeline prefix ("syncing: finishing: …") and any path already shown next to it.
        var message = error
        for prefix in ["syncing: ", "scan: ", "finishing: ", "pull: ", "generic: "] where message.hasPrefix(prefix) { message.removeFirst(prefix.count) }
        return message.prefix(1).uppercased() + message.dropFirst() + (message.hasSuffix(".") ? "" : ".")
    }
}

extension OfflineReason {
    /// Works out why a server isn't connected.
    /// - Parameters:
    ///   - addresses: the server's configured addresses.
    ///   - discovered: where discovery says it is.
    ///   - dials: Syncthing's last attempt per address, of all servers and including addresses that are no longer used.
    ///   - disconnect: why the last connection ended, if there was one.
    ///   - wasWelcomed: whether the server took part in the last connection rather than just hanging up.
    init(addresses: [String], discovered: [String] = [], dials: [String: SystemStatus.Probe], statistics: DeviceStatistics?, disconnect: String? = nil, wasWelcomed: Bool = false, isMacOffline: Bool, now: Date) {
        if isMacOffline {
            self = .macOffline
            return
        }
        // A folder whose encryption doesn't match takes the whole connection down, right after it was made.
        if let disconnect, disconnect.localizedCaseInsensitiveContains("encrypt") {
            self = .encryptionMismatch
            return
        }
        // Until the server has given up a dead connection, it treats every new one as an addition to it. It doesn't say on
        // those which folders it has, yet does announce changes, whereupon this Mac's Syncthing hangs up. (Seen with
        // v2.2.0, where that takes `ReceiveTimeout`: five minutes.)
        if let disconnect, disconnect.contains("folder is not running"), let seen = statistics?.lastSeen, now.timeIntervalSince(seen) < Self.memory {
            self = .staleConnection
            return
        }
        let fixed = addresses.filter { $0 != "dynamic" }
        let candidates = fixed.count < addresses.count ? fixed + discovered : fixed
        let relevant = dials.filter { address, _ in candidates.contains { Self.matches($0, address) } }

        // Syncthing has made sure that this is the right server, and yet it wasn't there: it hung up before saying
        // hello. It does that while it has enough connections, and those may be long dead. Otherwise this Mac is paused
        // or ignored there. An attempt that worked is followed by the server being seen, at practically the same moment.
        let seen = statistics?.lastSeen ?? .distantPast
        let isTurnedAway = relevant.values.contains { probe in
            guard probe.error == nil, let when = probe.when else { return false }
            return (3..<Self.memory).contains(now.timeIntervalSince(when)) && when.timeIntervalSince(seen) > 2
        }
        if isTurnedAway {
            self = now.timeIntervalSince(seen) < Self.memory ? .staleConnection : .notAccepted
            return
        }

        // This was established against real nodes. A server that doesn't know this Mac completes
        // the encrypted handshake and then hangs up: Syncthing counts it as "seen", with a connection that
        // lasted a second or two. A good connection can be that short too, but then the server says which folders
        // it has, and if it's gone the next attempt fails.
        if let seen = statistics?.lastSeen, now.timeIntervalSince(seen) < Self.memory, let duration = statistics?.lastConnectionDurationS, duration < 5,
           !wasWelcomed, !relevant.values.contains(where: { $0.error != nil && ($0.when ?? .distantPast) > seen }) {
            self = .notAccepted
            return
        }

        let reasons = relevant.sorted { $0.key < $1.key }.compactMap { address, probe in probe.error.map { Self.classify($0, address: address) } }
        if let reason = reasons.max(by: { $0.significance < $1.significance }), reason.significance > 0 {
            self = reason
        } else if relevant.isEmpty, fixed.isEmpty {
            self = .notDiscovered
        } else {
            self = .unknown
        }
    }

    /// How long an attempt says something. After a few that ended at once, Syncthing waits five minutes for the next.
    private static let memory: TimeInterval = 400

    /// Several addresses can fail in several ways. The higher, the more it says about the actual cause.
    private var significance: Int {
        switch self {
        case .wrongDevice: 5
        case .connectionRefused: 4
        case .noRoute: 3
        case .noResponse: 2
        case .hostNotFound: 1
        default: 0
        }
    }

    /// Dial keys carry a port even when the configured address doesn't.
    private static func matches(_ configured: String, _ dialled: String) -> Bool {
        configured == dialled || dialled.hasPrefix(configured + ":")
    }

    static func classify(_ error: String, address: String) -> OfflineReason {
        let text = error.lowercased()
        let port = URLComponents(string: address)?.port ?? 22000
        if text.contains("unexpected device") || text.contains("wrong device") || text.contains("unexpected certificate") { return .wrongDevice }
        if text.contains("connection refused") { return .connectionRefused(port: port) }
        if text.contains("no such host") || text.contains("server misbehaving") {
            return .hostNotFound(URLComponents(string: address)?.host ?? address)
        }
        if text.contains("no route to host") || text.contains("network is unreachable") || text.contains("host is down") {
            // This is also what a denied Local Network permission looks like, but only for nearby addresses.
            return isNearby(address) ? .noRoute : .noResponse(port: port)
        }
        if text.contains("timeout") || text.contains("timed out") || text.contains("deadline exceeded") { return .noResponse(port: port) }
        return .unknown
    }

    /// Private, link-local and Bonjour addresses: the ones macOS guards with the Local Network permission.
    static func isNearby(_ address: String) -> Bool {
        let host = (URLComponents(string: address)?.host ?? address).trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if host.hasSuffix(".local") || host.hasPrefix("fe80:") || host.hasPrefix("fd") && host.contains(":") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return !host.contains(".") && !host.contains(":") }
        return parts[0] == 10 || parts[0] == 192 && parts[1] == 168 || parts[0] == 172 && (16...31).contains(parts[1]) || parts[0] == 169 && parts[1] == 254
    }
}

extension ConflictedFile {
    /// Splits `report.sync-conflict-20261225-101500-CLV65TA.pdf` into its parts.
    static func parse(_ path: String) -> (original: String, date: Date?, deviceShort: String?)? {
        guard path.contains(".sync-conflict-"),
              let match = path.wholeMatch(of: /(.*)\.sync-conflict-(\d{8})-(\d{6})-?([A-Z2-7]{7})?(\.[^.\/]*)?/) else { return nil }
        let original = String(match.1) + (match.5.map(String.init) ?? "")
        // Without a name of its own, it would be about the folder that it's in, or the one above.
        guard let name = original.split(separator: "/", omittingEmptySubsequences: false).last, !["", ".", ".."].contains(name) else { return nil }
        return (original, parseConflictDate(datePart: match.2, timePart: match.3), match.4.map(String.init))
    }

    /// Parses `yyyyMMdd` + `HHmmss` in local Gregorian time without allocating a `DateFormatter`.
    private static func parseConflictDate(datePart: Substring, timePart: Substring) -> Date? {
        let d = datePart.utf8, t = timePart.utf8
        guard d.count == 8, t.count == 6 else { return nil }
        func digits(_ view: Substring.UTF8View, _ offset: Int, _ count: Int) -> Int? {
            var idx = view.index(view.startIndex, offsetBy: offset)
            var value = 0
            for _ in 0..<count {
                let digit = Int(view[idx]) - 48
                guard (0...9).contains(digit) else { return nil }
                value = value * 10 + digit
                idx = view.index(after: idx)
            }
            return value
        }
        guard let year = digits(d, 0, 4),
              let month = digits(d, 4, 2), (1...12).contains(month),
              let day = digits(d, 6, 2), (1...31).contains(day),
              let hour = digits(t, 0, 2), (0...23).contains(hour),
              let minute = digits(t, 2, 2), (0...59).contains(minute),
              let second = digits(t, 4, 2), (0...59).contains(second) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        guard components.isValidDate(in: calendar) else { return nil }
        return calendar.date(from: components)
    }
}
