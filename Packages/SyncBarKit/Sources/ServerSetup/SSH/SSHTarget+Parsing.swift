import Foundation

extension SSHTarget {
    /// Reads a server the way people have it at hand: a name from `~/.ssh/config`, `user@host`,
    /// `host:2222`, `ssh://user@host:2222`, or the whole `ssh -p 2222 user@host` line copied from a
    /// hosting panel. `nil` if it can't be one of these.
    public init?(parsing input: String) {
        var words = input.split(whereSeparator: \.isWhitespace).map(String.init)[...]
        if words.count > 1, words.first == "ssh" { words = words.dropFirst() }

        var user: String?
        var port: Int?
        var address: String?
        while let word = words.popFirst() {
            if word.hasPrefix("-p") || word.hasPrefix("-l") {
                guard let value = word.count > 2 ? String(word.dropFirst(2)) : words.popFirst() else { return nil }
                if word.hasPrefix("-l") {
                    user = value
                } else {
                    guard let number = Self.port(value) else { return nil }
                    port = number
                }
            } else if address == nil {
                address = word
            } else {
                return nil
            }
        }

        guard var host = address else { return nil }
        if host.hasPrefix("ssh://") {
            host.removeFirst("ssh://".count)
            if host.hasSuffix("/") { host.removeLast() }
        }
        // Everything before the last "@" is the user: names like "me@example.com" exist.
        if let at = host.lastIndex(of: "@") {
            user = user ?? String(host[..<at])
            host = String(host[host.index(after: at)...])
        }
        if host.hasPrefix("["), let end = host.lastIndex(of: "]") {
            let rest = host[host.index(after: end)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":"), let number = Self.port(rest.dropFirst()) else { return nil }
                port = port ?? number
            }
            host = String(host[host.index(after: host.startIndex)..<end])
        } else if host.count(where: { $0 == ":" }) == 1, let colon = host.firstIndex(of: ":") {
            // More than one colon is a bare IPv6 address.
            guard let number = Self.port(host[host.index(after: colon)...]) else { return nil }
            port = port ?? number
            host = String(host[..<colon])
        }

        // A leading dash would be read as an option by ssh: "-oProxyCommand=…" runs a command.
        guard !host.isEmpty, !host.hasPrefix("-"), !host.contains("/"), user?.isEmpty != true, user?.hasPrefix("-") != true,
              !(host + (user ?? "")).unicodeScalars.contains(where: \.isControl) else { return nil }
        self.init(destination: user.map { "\($0)@\(host)" } ?? host, port: port)
    }

    /// What to pass to ssh. Every way in goes through here, so nothing that looks like an option gets by.
    func resolved() throws(ServerSetupError) -> SSHTarget {
        guard var target = SSHTarget(parsing: destination) else {
            throw .failed(step: .connect, message: "“\(destination)” isn’t an address for SSH. It should look like “user@example.com”, or be a name from your ssh configuration, which is also the place for any options.")
        }
        target.port = port ?? target.port
        return target
    }

    private static func port(_ text: some StringProtocol) -> Int? {
        Int(text).flatMap { (1...65535).contains($0) ? $0 : nil }
    }
}
