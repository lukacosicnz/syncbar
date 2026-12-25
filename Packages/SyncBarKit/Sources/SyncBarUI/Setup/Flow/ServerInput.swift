import Foundation
import ServerSetup

/// Reads what people type or paste as an SSH destination: `sam@server`, an alias, `server:2222`, or the
/// whole command line `ssh -p 2222 sam@server`.
enum SSHDestinationInput {
    static func parse(_ input: String) -> SSHTarget? {
        var words = input.split(whereSeparator: \.isWhitespace).map(String.init)
        if words.count > 1, words.first == "ssh" { words.removeFirst() }
        var port: Int?
        if let flag = words.firstIndex(of: "-p"), words.indices.contains(flag + 1) {
            guard let number = Int(words[flag + 1]), isPort(number) else { return nil }
            port = number
            words.removeSubrange(flag...(flag + 1))
        }
        // A leading dash would reach ssh as an option instead of a name.
        guard words.count == 1, var name = words.first, !name.hasPrefix("-") else { return nil }

        if name.hasPrefix("ssh://") {
            guard let parts = URLComponents(string: name), let host = parts.host, !host.isEmpty else { return nil }
            name = (parts.user.map { $0 + "@" } ?? "") + host
            port = parts.port ?? port
        } else if let match = name.wholeMatch(of: /([^:]+):(\d+)/), let number = Int(match.2), isPort(number) {
            name = String(match.1)
            port = number
        }
        return name.isEmpty || name.hasSuffix("@") ? nil : SSHTarget(destination: name, port: port)
    }

    static func isPort(_ number: Int) -> Bool { (1...65_535).contains(number) }

    /// The part people recognize the server by.
    static func hostName(_ destination: String) -> String {
        destination.split(separator: "@").last.map(String.init) ?? destination
    }
}

/// Turns a host name or IP address into the addresses Syncthing expects.
enum ServerAddressInput {
    private static let schemes: Set<String> = ["tcp", "tcp4", "tcp6", "quic", "quic4", "quic6", "relay"]

    /// Empty input gives an empty list: Syncthing then looks for the server by itself. `nil` means that this
    /// can't be an address.
    static func addresses(_ input: String) -> [String]? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return [] }
        guard !text.contains(where: \.isWhitespace) else { return nil }

        if let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(), text.contains("://") {
            if schemes.contains(scheme) { return parts.host?.isEmpty == false ? [text, "dynamic"] : nil }
            // The address of the web interface names the right machine, just not the right port.
            guard ["http", "https", "ssh"].contains(scheme), let host = parts.host, !host.isEmpty else { return nil }
            return both(host)
        }
        // An IPv6 address needs brackets before a port can follow.
        let isBareIPv6 = text.count { $0 == ":" } > 1 && !text.hasPrefix("[")
        let host = isBareIPv6 ? "[\(text)]" : text
        guard let parts = URLComponents(string: "tcp://" + host), parts.host?.isEmpty == false, parts.path.isEmpty, parts.user == nil else { return nil }
        return both(host)
    }

    /// Syncthing listens on both by default, and `dynamic` keeps working when the address changes.
    private static func both(_ host: String) -> [String] { ["tcp://\(host)", "quic://\(host)", "dynamic"] }
}
