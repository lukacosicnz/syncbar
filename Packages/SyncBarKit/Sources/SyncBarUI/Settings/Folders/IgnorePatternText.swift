import Foundation
import SyncCore

/// Ignore patterns as text in an editor, one per line.
nonisolated enum IgnorePatternText {
    /// macOS keeps custom folder icons in a file called "Icon" plus a carriage return, and people ignore it with
    /// that character in the pattern. An editor would break the line there and saving would then change the
    /// pattern, so the character gets a visible stand-in.
    private static let visibleReturn = "␍"

    static func text(_ patterns: [String]) -> String {
        patterns.map { $0.replacing("\r", with: visibleReturn) }.joined(separator: "\n")
    }

    static func patterns(_ text: String) -> [String] {
        var lines = lines(text).map { $0.replacing(visibleReturn, with: "\r") }
        while lines.last?.allSatisfy(\.isWhitespace) == true { lines.removeLast() }
        return lines
    }

    /// Lines that do something, leaving out blank ones and comments.
    static func ruleCount(_ patterns: [String]) -> Int {
        patterns.count { !$0.allSatisfy(\.isWhitespace) && !isComment($0) }
    }

    static func isComment(_ line: some StringProtocol) -> Bool { line.trimmingPrefix(while: \.isWhitespace).hasPrefix("//") }

    static func contains(_ preset: IgnorePreset, in text: String) -> Bool {
        Set(patterns(text)).isSuperset(of: preset.patterns)
    }

    static func adding(_ preset: IgnorePreset, to text: String) -> String {
        let existing = patterns(text)
        return self.text(existing + preset.patterns.filter { !existing.contains($0) })
    }

    static func removing(_ preset: IgnorePreset, from text: String) -> String {
        self.text(patterns(text).filter { !preset.patterns.contains($0) })
    }

    /// Syncthing names the pattern it can't read, followed by words that only help its authors.
    static func explanation(of message: String) -> String {
        guard let match = message.firstMatch(of: #/invalid pattern (".*") in ignore file: (.*)/#.ignoresCase()) else { return message }
        let quoted = String(match.1)
        let pattern = (try? JSONDecoder().decode(String.self, from: Data(quoted.utf8))) ?? String(quoted.dropFirst().dropLast())
        return match.2.contains("unexpected end")
            ? String(localized: "“\(pattern)” has a bracket that isn’t closed.")
            : String(localized: "“\(pattern)” isn’t a valid pattern.")
    }

    private static func lines(_ text: String) -> [String] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    }
}
