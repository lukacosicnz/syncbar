import Foundation
import Network

/// A way to reach a server, as people write it: `203.0.113.5`, `nas.local:22001`, `2001:db8::1`.
///
/// Syncthing wants one URL per protocol. Two that differ only in that are shown and edited as one.
nonisolated enum ServerAddress: Hashable, Identifiable {
    enum Transport: Hashable, CaseIterable { case any, tcp, quic }

    case host(String, port: Int, Transport)
    /// Anything with a scheme this editor doesn't take apart (`relay://…`, `tcp4://…`), kept as it is.
    case other(String)

    static let defaultPort = 22000

    var id: String { urls.joined(separator: " ") }

    var urls: [String] {
        switch self {
        case .other(let url): [url]
        case .host(let host, let port, let transport):
            transport.schemes.map { "\($0)://\(Self.bracketed(host, isInURL: true)):\(port)" }
        }
    }

    /// The usual port goes without saying.
    var text: String {
        switch self {
        case .other(let url): url
        case .host(let host, let port, _): port == Self.defaultPort ? host : "\(Self.bracketed(host)):\(port)"
        }
    }

    private static func bracketed(_ host: String, isInURL: Bool = false) -> String {
        guard host.contains(":") else { return host }
        // An IPv6 zone such as "%en0" has to be escaped inside a URL.
        return "[" + (isInURL ? host.replacing("%", with: "%25") : host) + "]"
    }
}

nonisolated extension ServerAddress.Transport {
    var schemes: [String] {
        switch self {
        case .any: ["tcp", "quic"]
        case .tcp: ["tcp"]
        case .quic: ["quic"]
        }
    }
}

// MARK: - Parsing

nonisolated extension ServerAddress {
    enum ParseError: LocalizedError, Equatable {
        case empty
        case webAddress(host: String)
        case invalidPort(String)
        case invalidIPAddress(String)
        case invalidHost(String)

        var errorDescription: String? {
            switch self {
            case .empty: "Enter a name or an IP address."
            case .webAddress(let host): "That’s the address of a web page. Enter just “\(host)”."
            case .invalidPort(let port): "“\(port)” isn’t a port. Ports are numbers from 1 to 65535."
            case .invalidIPAddress(let address): "“\(address)” isn’t a complete IP address."
            case .invalidHost(let host): "“\(host)” isn’t a valid name or IP address."
            }
        }
    }

    init(parsing input: String) throws(ParseError) {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw .empty }

        var transport = Transport.any
        if let end = text.range(of: "://") {
            let scheme = text[..<end.lowerBound].lowercased()
            let rest = String(text[end.upperBound...])
            switch scheme {
            case "tcp": transport = .tcp
            case "quic": transport = .quic
            case "http", "https": throw .webAddress(host: Self.hostPart(rest))
            case "ssh": break
            default:
                guard !rest.isEmpty else { throw .empty }
                self = .other(scheme + "://" + rest)
                return
            }
            text = rest
        }
        // Left over from an ssh command or a copied URL.
        if let at = text.lastIndex(of: "@") { text = String(text[text.index(after: at)...]) }
        if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }

        let (host, port) = try Self.split(text)
        self = .host(try Self.validated(host), port: port, transport)
    }

    private static func split(_ text: String) throws(ParseError) -> (host: String, port: Int) {
        func number(_ text: Substring) throws(ParseError) -> Int {
            guard let port = Int(text), (1...65535).contains(port) else { throw .invalidPort(String(text)) }
            return port
        }
        if text.hasPrefix("["), let end = text.firstIndex(of: "]") {
            let host = String(text[text.index(after: text.startIndex)..<end]).replacing("%25", with: "%")
            let rest = text[text.index(after: end)...]
            guard !rest.isEmpty, rest != ":" else { return (host, defaultPort) }
            guard rest.hasPrefix(":") else { throw .invalidHost(text) }
            return (host, try number(rest.dropFirst()))
        }
        // Several colons without brackets can only be an IPv6 address.
        guard text.count(where: { $0 == ":" }) == 1, let colon = text.firstIndex(of: ":") else { return (text, defaultPort) }
        let port = text[text.index(after: colon)...]
        return (String(text[..<colon]), port.isEmpty ? defaultPort : try number(port))
    }

    private static func validated(_ host: String) throws(ParseError) -> String {
        guard !host.isEmpty else { throw .empty }
        if host.contains(":") {
            guard IPv6Address(host) != nil else { throw .invalidIPAddress(host) }
            return host
        }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            // IPv4Address also accepts historical short forms such as "10.1", which here can only be a typo.
            let parts = host.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) else { throw .invalidIPAddress(host) }
            return host
        }
        let name = host.hasSuffix(".") ? String(host.dropLast()) : host
        // Turns "münchen.example" into the form name servers understand.
        var components = URLComponents()
        components.host = name
        let ascii = components.encodedHost ?? name
        let labels = ascii.split(separator: ".", omittingEmptySubsequences: false)
        let isValid = ascii.count <= 253 && labels.allSatisfy { label in
            (1...63).contains(label.count) && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
        guard isValid else { throw .invalidHost(host) }
        return ascii.lowercased()
    }

    /// The host of a pasted web address, for the hint. Falls back to the whole text.
    private static func hostPart(_ text: String) -> String {
        URLComponents(string: "http://" + text)?.host.flatMap { $0.isEmpty ? nil : $0 } ?? text
    }
}

// MARK: - Lists

/// All the ways to reach one server.
nonisolated struct ServerAddressList: Equatable {
    /// Ask Syncthing's discovery, on the local network and on the internet. Written as `dynamic`.
    var isAutomatic: Bool
    var addresses: [ServerAddress]

    private static let automatic = "dynamic"

    /// Reads what Syncthing has stored. Pairs of TCP and QUIC for the same place become one entry.
    init(urls: [String]) {
        isAutomatic = urls.isEmpty || urls.contains(Self.automatic)
        addresses = []
        for url in urls where url != Self.automatic { add((try? ServerAddress(parsing: url)) ?? .other(url)) }
    }

    /// Never empty: Syncthing itself falls back to `dynamic` when no address is left.
    var urls: [String] {
        let urls = addresses.flatMap(\.urls)
        return isAutomatic || urls.isEmpty ? urls + [Self.automatic] : urls
    }

    /// Adds an address, or widens an existing one for the same place.
    mutating func add(_ new: ServerAddress) {
        guard case .host(let host, let port, let transport) = new else {
            if !addresses.contains(new) { addresses.append(new) }
            return
        }
        for (index, address) in addresses.enumerated() {
            guard case .host(host, port, let existing) = address else { continue }
            if existing != transport { addresses[index] = .host(host, port: port, .any) }
            return
        }
        addresses.append(new)
    }

    /// Adds everything in `text`, which may be a list copied from Syncthing's web interface.
    mutating func add(parsing text: String) throws(ServerAddress.ParseError) {
        var copy = self
        let parts = text.split { $0 == "," || $0.isWhitespace }.map(String.init)
        guard !parts.isEmpty else { throw .empty }
        for part in parts {
            if part.lowercased() == Self.automatic { copy.isAutomatic = true } else { copy.add(try ServerAddress(parsing: part)) }
        }
        self = copy
    }
}
