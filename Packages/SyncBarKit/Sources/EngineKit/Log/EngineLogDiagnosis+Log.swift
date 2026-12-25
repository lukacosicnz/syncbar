import Foundation

/// Every way of failing at the start ends with the same exit code. Only the log says which one it was.
extension EngineLogDiagnosis {
    /// Why the most recent start in this log failed, or `nil` if it went well or is still going.
    ///
    /// `isCut` means that the log doesn't begin with a start. Whoever wrote that much before the next one did get up.
    init?(log: String, isCut: Bool = false) {
        var start = StartAttempt()
        start.isUp = isCut
        for line in log.split(whereSeparator: \.isNewline) { start.add(LogEntry(line)) }
        guard let reason = start.reasonForFailure else { return nil }
        self.init(reason)
    }

    private init(_ entry: LogEntry) {
        let detail = entry.error ?? ""
        if entry.message.contains("is another Syncthing instance already running") {
            self = .lockedByAnotherInstance
        } else if entry.message.hasPrefix("Failed to start API"), let match = detail.firstMatch(of: /:(\d+): bind: address already in use/), let port = Int(match.1) {
            self = .portInUse(port)
        } else if detail.contains("is newer than supported version") {
            self = .configurationTooNew
        } else if entry.message.hasPrefix("Failed to initialize config"), let problem = detail.wholeMatch(of: /failed to load config: (.*)/) {
            self = .configurationInvalid(String(problem.1))
        } else {
            self = .other(detail.isEmpty ? entry.message : "\(entry.message): \(detail)")
        }
    }
}

/// Follows one start of Syncthing through the log, which holds all of them, one after the other.
private struct StartAttempt {
    /// The complaint after which Syncthing is known to give up.
    private var fatal: LogEntry?
    private var lastError: LogEntry?
    private var lastWarning: LogEntry?
    /// Everything that can keep Syncthing from starting lies behind it.
    var isUp = false
    private var hasEnded = false

    /// Errors about folders and connections are normal, also during the start, so what Syncthing is known to
    /// give up over comes first. Failing that, the last words before the end are the best guess.
    var reasonForFailure: LogEntry? {
        fatal ?? (isUp ? nil : lastError ?? (hasEnded ? lastWarning : nil))
    }

    mutating func add(_ entry: LogEntry) {
        if entry.isIntroduction {
            self = StartAttempt()
        } else if Self.fatalBeforeIntroduction.contains(where: entry.message.hasPrefix) {
            self = StartAttempt()
            fatal = entry
        } else if entry.message == "Loaded configuration" {
            isUp = true
        } else if entry.message == "Exiting" {
            hasEnded = true
        } else if Self.fatalAnytime.contains(where: entry.message.hasPrefix) || (!isUp && Self.fatal.contains(where: entry.message.hasPrefix)) {
            fatal = fatal ?? entry // The first one is the cause, any others are consequences.
        } else if entry.level == "ERR" {
            lastError = entry
        } else if entry.level == "WRN" {
            lastWarning = entry
        }
    }

    /// Syncthing introduces itself once it knows that it is alone. A complaint from before that is the
    /// beginning of a new attempt, not the end of the one above it.
    private static let fatalBeforeIntroduction = [
        "Failed to acquire lock", "Failed to ensure directory exists", "Failed to set log file path",
        "Failed to start the main Syncthing process", "syncthing: error: ", "dyld[",
    ]
    private static let fatal = [
        "Failed to initialize config", "Failed to start API", "Error opening database", "Failed to migrate old-style database",
        "Failed to load/generate certificate", "Failed to start Syncthing", "Failed to list folders", "Failed to drop index IDs",
        "Failed to perform global migration", "Database error when getting previous version", "Short device IDs are in conflict",
    ]
    /// The last two are the first line of a Go crash report.
    private static let fatalAnytime = ["Syncthing stopped with error", "panic: ", "fatal error: "]
}

/// One line of Syncthing's log: `2026-12-25 20:03:35 ERR Failed to start API (error="listen tcp …" log.pkg=syncthing)`.
struct LogEntry: Sendable, Equatable {
    /// `INF`, `WRN` or `ERR`. `nil` for text that doesn't come from the logger, such as a crash report.
    var level: String?
    var message: String
    /// The value of `error=`.
    var error: String?

    init(_ line: Substring) {
        guard let match = line.wholeMatch(of: /[\d-]{10} [\d:]{8} ([A-Z]{3}) (.*)/) else {
            message = line.trimmingCharacters(in: .whitespaces)
            return
        }
        level = String(match.1)
        let text = match.2
        // Messages can contain parentheses of their own, details always look like `(key=value`.
        let details = text.firstRange(of: /\ \([\w.]+=/)
        message = String(text[..<(details?.lowerBound ?? text.endIndex)])
        guard let details, let value = text[details.lowerBound...].firstMatch(of: /[( ]error=(?:"((?:[^"\\]|\\.)*)"|([^ )]+))/) else { return }
        error = value.1.map { String($0).replacing(#"\""#, with: "\"").replacing(#"\\"#, with: #"\"#) } ?? value.2.map(String.init)
    }

    /// The version line.
    var isIntroduction: Bool { level == "INF" && message.hasPrefix("syncthing v") }
}
