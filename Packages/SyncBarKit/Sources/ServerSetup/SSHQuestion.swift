import Foundation

/// What ssh wants to know, worked out from the prompt it passes to its askpass program.
public enum SSHQuestion: Sendable, Equatable {
    case password(account: String?)
    case passphrase(key: String)
    /// Whatever else a server's login process comes up with, in any language. ssh doesn't tell whether the answer
    /// may be seen, so everything is a secret that isn't obviously a one-time code.
    case other(prompt: String, isSecret: Bool)
    /// First contact. The answer has to be "yes" or "no".
    case newServer(host: String, fingerprint: String?)
    /// Yes or no, by exit status rather than by words.
    case confirmation(String)
    /// Nothing to answer: ssh is waiting for a security key to be touched, for example.
    case notice(String)

    /// - Parameter hint: the value of `SSH_ASKPASS_PROMPT`.
    public init(prompt: String, hint: String?) {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if hint == "none" {
            self = .notice(text)
        } else if !text.hasPrefix("("), text.contains("continue connecting") || text.hasPrefix("Please type 'yes'") {
            // ssh puts "(user@server)" in front of whatever a server asks. Only its own word counts here.
            let host = text.firstMatch(of: /host '([^']+)'/).map { String($0.1) }
            let fingerprint = text.firstMatch(of: /fingerprint is:? ?(\S+[^.\s])/).map { String($0.1) }
            self = .newServer(host: host?.split(separator: " ").first.map(String.init) ?? "", fingerprint: fingerprint)
        } else if hint == "confirm" {
            self = .confirmation(text)
        } else if let match = text.firstMatch(of: /^enter passphrase for (?:key )?'?([^']+?)'?:?$/.ignoresCase()) {
            // Again, a server must not get at the passphrase by asking for it in the same words.
            self = .passphrase(key: (String(match.1) as NSString).lastPathComponent)
        } else if let match = text.firstMatch(of: /^(?:\((\S+@\S+?)\) )?(?:(\S+@\S+?)'s )?password(?: for \S+)?:?$/.ignoresCase()) {
            self = .password(account: (match.1 ?? match.2).map(String.init))
        } else {
            // Some want the password and the code in one line.
            self = .other(prompt: text, isSecret: text.contains(/passw|passphrase/.ignoresCase()) || !text.contains(/\b(code|otp|one-time|2fa|token)\b/.ignoresCase()))
        }
    }

    /// ssh asks the same thing again if an answer was wrong, without a word about it, and starts the helper anew each
    /// time. So the questions of one login, never the answers, are noted in a file for as long as that takes.
    public static func isRepeated(_ prompt: String, notes: URL) -> Bool {
        let line = prompt.split(whereSeparator: \.isNewline).joined(separator: " ")
        let earlier = ((try? String(contentsOf: notes, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        try? Data((earlier + [line, ""]).joined(separator: "\n").utf8).write(to: notes)
        return earlier.contains(line)
    }
}
