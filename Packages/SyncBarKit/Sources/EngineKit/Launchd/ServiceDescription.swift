import Foundation

/// What `launchctl print` says about one loaded job.
///
/// Apple calls that output "NOT API in any sense at all", and there is no API that tells as much. So this
/// looks at a handful of lines, ignores everything else and treats a missing one as "don't know".
struct ServiceDescription: Sendable, Equatable {
    enum Exit: Sendable, Equatable {
        /// It hasn't finished a run yet, or launchd doesn't say how that went.
        case none
        case code(Int)
        case signal(Int?)
    }

    /// launchd's own word for it: `running`, `spawn scheduled`, `not running`, `SIGTERMed`, …
    var state: String?
    var pid: pid_t?
    /// How often it was started since it was loaded.
    var runs: Int?
    /// How the previous run ended.
    var lastExit: Exit = .none

    init(_ output: String) {
        let lines = output.split(whereSeparator: \.isNewline)
        // The job's own fields are indented by one tab. Deeper down, its coalitions have a "state" too.
        var fields = Self.fields(in: lines.filter { $0.hasPrefix("\t") && !$0.hasPrefix("\t\t") })
        if fields["state"] == nil, fields["pid"] == nil { fields = Self.fields(in: lines) }

        state = fields["state"]
        pid = fields["pid"].flatMap(pid_t.init).flatMap { $0 > 0 ? $0 : nil }
        runs = fields["runs"].flatMap { Int($0) }
        if let signal = fields["last terminating signal"] {
            lastExit = .signal(signal.split(separator: ":").last.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) })
        } else if let code = fields["last exit code"].flatMap({ Int($0.prefix { $0.isNumber || $0 == "-" }) }) {
            lastExit = .code(code) // "0", or with a name: "78: EX_CONFIG"
        }
    }

    private static func fields(in lines: [Substring]) -> [String: String] {
        let pairs = lines.compactMap { line -> (String, String)? in
            guard let separator = line.range(of: " = ") else { return nil }
            return (line[..<separator.lowerBound].trimmingCharacters(in: .whitespaces), line[separator.upperBound...].trimmingCharacters(in: .whitespaces))
        }
        return Dictionary(pairs) { first, _ in first }
    }

    /// It was told to quit and is still at it. launchd accepts commands for such a job and forgets them.
    var isShuttingDown: Bool { state.map { $0.hasPrefix("SIG") } ?? false }
    var isRunning: Bool { pid != nil && !isShuttingDown }
}

extension ServiceDescription.Exit {
    /// Whether the run ended because something went wrong.
    var isFailure: Bool {
        switch self {
        case .none: false
        // 3 is a restart that was asked for, 4 a restart into a version Syncthing just installed.
        case .code(let code): ![0, 3, 4].contains(code)
        case .signal(let signal): signal != Int(SIGTERM)
        }
    }

    var code: Int? { if case .code(let code) = self { code } else { nil } }
}
