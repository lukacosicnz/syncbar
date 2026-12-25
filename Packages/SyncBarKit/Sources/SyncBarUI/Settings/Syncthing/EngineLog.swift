import Foundation

/// Syncthing's log, taken apart for reading.
///
/// A line looks like `2026-12-25 20:02:41 WRN Dialing device failed (device=N25L3X7)`. Anything else, such
/// as a stack trace, belongs to the line before it.
nonisolated enum EngineLog {
    enum Level: Int, CaseIterable, Comparable {
        case debug, info, warning, error
        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }

        fileprivate init?(_ code: Substring) {
            // The level may carry an offset, as in "INF+1".
            switch code.prefix(3) {
            case "DBG": self = .debug
            case "INF": self = .info
            case "WRN": self = .warning
            case "ERR": self = .error
            default: return nil
            }
        }
    }

    struct Line: Equatable, Identifiable {
        var id: Int
        /// `2026-12-25 20:02:41`, as written.
        var time: String
        var level: Level
        var message: String
    }

    static func parse(_ text: String) -> [Line] {
        var lines: [Line] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let parts = raw.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            if parts.count == 4, parts[0].count == 10, let level = Level(parts[2]) {
                lines.append(Line(id: lines.count, time: "\(parts[0]) \(parts[1])", level: level, message: withoutSource(parts[3])))
            } else if lines.isEmpty {
                lines.append(Line(id: 0, time: "", level: .info, message: String(raw)))
            } else {
                lines[lines.count - 1].message += "\n" + raw
            }
        }
        return lines
    }

    static func filtered(_ lines: [Line], from level: Level, containing query: String) -> [Line] {
        lines.filter { $0.level >= level && (query.isEmpty || $0.message.localizedCaseInsensitiveContains(query) || $0.time.contains(query)) }
    }

    /// The module that wrote a line only means something to Syncthing's developers.
    private static func withoutSource(_ message: Substring) -> String {
        guard message.hasSuffix(")"), let source = message.range(of: "log.pkg=", options: .backwards), !message[source.lowerBound...].contains(" ") else { return String(message) }
        let rest = message[..<source.lowerBound].trimmingCharacters(in: .whitespaces)
        return rest.hasSuffix("(") ? rest.dropLast().trimmingCharacters(in: .whitespaces) : rest + ")"
    }
}

nonisolated extension EngineLog.Level {
    /// Written out next to the colour, padded so that messages line up.
    var label: String {
        switch self {
        case .debug: "DEBUG"
        case .info: "INFO"
        case .warning: "WARNING"
        case .error: "ERROR"
        }
    }
}
