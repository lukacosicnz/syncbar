import Foundation

/// Reads the servers people already have in `~/.ssh/config`, so they can pick one instead of typing it.
///
/// This only feeds a menu. Connecting always goes through the real `ssh`, which reads the file by itself
/// and knows every option; what this parser doesn't understand is merely missing from the suggestions.
public enum SSHConfig {
    /// Every concrete `Host` in the file and the files it includes, in order and without duplicates.
    /// Patterns such as `*.example.com` or `!backup` aren't places to connect to and are left out, but
    /// the user and host names they set for others do count.
    public static func hosts(file: URL = .homeDirectory.appending(path: ".ssh/config")) -> [SSHHost] {
        var reader = Reader(folder: file.deletingLastPathComponent())
        reader.read(file, within: [], includedFrom: [])

        var seen: Set<String> = []
        return reader.sections.flatMap { section in
            (section.conditions.last?.patterns ?? []).filter { !$0.isEmpty && !$0.contains { "*?!".contains($0) } && section.applies(to: $0) }
        }.compactMap { alias in
            guard seen.insert(alias).inserted else { return nil }
            // Like ssh: the first value found wins, whichever section it's in.
            let matching = reader.sections.filter { $0.applies(to: alias) }
            return SSHHost(
                alias: alias,
                hostName: matching.lazy.compactMap(\.hostName).first?.replacing("%h", with: alias),
                user: matching.lazy.compactMap(\.user).first)
        }
    }

    /// The patterns of one `Host` line.
    struct HostList: Equatable {
        var patterns: [String]

        func matches(_ host: String) -> Bool {
            let excluded = patterns.contains { $0.hasPrefix("!") && Self.matches(host[...], $0.dropFirst()) }
            return !excluded && patterns.contains { !$0.hasPrefix("!") && Self.matches(host[...], $0[...]) }
        }

        private static func matches(_ text: Substring, _ pattern: Substring) -> Bool {
            guard let symbol = pattern.first else { return text.isEmpty }
            switch symbol {
            case "*": return matches(text, pattern.dropFirst()) || (!text.isEmpty && matches(text.dropFirst(), pattern))
            case "?": return !text.isEmpty && matches(text.dropFirst(), pattern.dropFirst())
            default: return text.first == symbol && matches(text.dropFirst(), pattern.dropFirst())
            }
        }
    }

    /// The settings between two `Host`, `Match` or `Include` lines.
    private struct Section {
        /// All of these have to match: a file included below a `Host` line only counts for that host.
        var conditions: [HostList]
        /// Below a `Match` line, whose conditions only ssh itself can evaluate.
        var isUndecidable = false
        var hostName: String?
        var user: String?

        func applies(to host: String) -> Bool { !isUndecidable && conditions.allSatisfy { $0.matches(host) } }
    }

    private struct Reader {
        /// Where relative `Include` paths start, no matter which file they're in.
        let folder: URL
        var sections: [Section] = []

        mutating func read(_ file: URL, within outer: [HostList], includedFrom ancestors: [String]) {
            let path = file.resolvingSymlinksInPath().path(percentEncoded: false)
            guard !ancestors.contains(path), let data = try? Data(contentsOf: file) else { return }

            var section = Section(conditions: outer)
            for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
                guard let (keyword, arguments) = SSHConfig.parse(line), let first = arguments.first else { continue }
                switch keyword {
                case "host":
                    sections.append(section)
                    section = Section(conditions: outer + [HostList(patterns: arguments)])
                case "match":
                    sections.append(section)
                    section = Section(conditions: outer, isUndecidable: arguments.map { $0.lowercased() } != ["all"])
                case "hostname":
                    section.hostName = section.hostName ?? first
                case "user":
                    section.user = section.user ?? first
                case "include":
                    sections.append(section)
                    for file in arguments.flatMap(files(matching:)) {
                        read(file, within: section.conditions, includedFrom: ancestors + [path])
                    }
                    section.hostName = nil
                    section.user = nil
                default:
                    break
                }
            }
            sections.append(section)
        }

        private func files(matching pattern: String) -> [URL] {
            let absolute = pattern.hasPrefix("/") || pattern.hasPrefix("~") ? pattern : folder.path(percentEncoded: false) + "/" + pattern
            var result = glob_t()
            defer { globfree(&result) }
            guard glob(absolute, GLOB_TILDE, nil, &result) == 0, let paths = result.gl_pathv else { return [] }
            return (0..<Int(result.gl_pathc)).compactMap { index in paths[index].map { URL(filePath: String(cString: $0)) } }
        }
    }

    /// Splits a line into its keyword, in lower case, and its arguments. Quotes group, a backslash
    /// escapes, `#` starts a comment, and the keyword may be followed by `=` instead of a space.
    static func parse(_ line: some StringProtocol) -> (keyword: String, arguments: [String])? {
        var words: [String] = []
        var word: String?
        var quote: Character?
        var characters = line.trimmingCharacters(in: .whitespaces)[...]

        func isEscapable(_ character: Character?) -> Bool { character.map { "\"'\\ ".contains($0) } ?? false }
        while let character = characters.popFirst() {
            if character == "\\", isEscapable(characters.first), let escaped = characters.popFirst() {
                word = (word ?? "") + String(escaped)
            } else if character == quote {
                quote = nil
            } else if quote != nil {
                word?.append(character)
            } else if character == "\"" || character == "'" {
                quote = character
                word = word ?? ""
            } else if character == "#", word == nil {
                break
            } else if character.isWhitespace || (character == "=" && words.isEmpty) {
                if let finished = word { words.append(finished) }
                word = nil
                // At most one "=" belongs to the keyword. Any other is part of a value.
                if words.count == 1 {
                    characters = characters.drop(while: \.isWhitespace)
                    if character != "=", characters.first == "=" { characters = characters.dropFirst().drop(while: \.isWhitespace) }
                }
            } else {
                word = (word ?? "") + String(character)
            }
        }
        if let word { words.append(word) }
        guard let keyword = words.first else { return nil }
        return (keyword.lowercased(), Array(words.dropFirst()))
    }
}
