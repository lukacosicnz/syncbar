import Foundation

/// A line the script printed for the app.
///
/// Login scripts, banners and the programs the script runs print whatever they like to the same place.
/// The script therefore starts its own lines with a mark that's random for every run, and everything
/// else is only shown as details.
enum RemoteMessage: Equatable {
    case began(ServerSetupStep)
    case finished(ServerSetupStep, String)
    case warning(String)
    case fact(name: String, value: String)
    case failed(kind: String, message: String)
    /// The server can't download Syncthing. Send it the build for this platform, then close the input.
    case send(platform: String)
    /// Printed while something takes long. Its only purpose is to fail when nobody is listening.
    case alive
    case end

    static func randomMark() -> String { "syncbar-" + String(UInt64.random(in: .min ... .max), radix: 36) }

    /// Separates a line into the message and anything else on it. A login script that prints something
    /// without a line break ends up on the same line as the first message.
    static func parse(_ line: String, mark: String) -> (noise: String?, message: RemoteMessage?) {
        guard let range = line.range(of: mark + " "), let message = RemoteMessage(words: line[range.upperBound...]) else {
            return (printable(line), nil)
        }
        return (printable(String(line[..<range.lowerBound])), message)
    }

    private init?(words text: Substring) {
        func split(_ text: Substring) -> (String, Substring) {
            let parts = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            return (String(parts.first ?? ""), parts.count > 1 ? parts[1] : "")
        }
        let (verb, rest) = split(text)
        let (first, second) = split(rest)
        let value = second.trimmingCharacters(in: .whitespaces)
        switch verb {
        case "begin": guard let step = ServerSetupStep(rawValue: first) else { return nil }; self = .began(step)
        case "finish": guard let step = ServerSetupStep(rawValue: first) else { return nil }; self = .finished(step, value)
        case "warn": self = .warning(rest.trimmingCharacters(in: .whitespaces))
        case "fact": self = .fact(name: first, value: value)
        case "fail": self = .failed(kind: first, message: value)
        case "send": self = .send(platform: first)
        case "alive": self = .alive
        case "end": self = .end
        default: return nil
        }
    }

    /// Makes a line of terminal output fit for a text view: without colours, cursor movements and other
    /// control characters. `nil` if nothing is left of it.
    static func printable(_ line: String) -> String? {
        let text = line.replacing(#/\u{1B}(\[[0-9;?]*[A-Za-z]|\][^\u{07}]*\u{07}|[()][A-Z0-9])/#, with: "")
        let clean = String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 == "\t" || !$0.isControl }))
        guard !clean.allSatisfy(\.isWhitespace) else { return nil }
        return clean.count > 2000 ? clean.prefix(2000) + "…" : clean
    }
}

extension Unicode.Scalar {
    /// Unlike `CharacterSet.controlCharacters`, this leaves out the invisible joiners that hold emoji together.
    var isControl: Bool { properties.generalCategory == .control }
}
