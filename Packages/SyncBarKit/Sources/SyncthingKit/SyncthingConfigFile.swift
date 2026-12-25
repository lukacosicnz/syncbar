import Foundation

/// The parts of Syncthing's `config.xml` needed to find and talk to a daemon without asking the user.
///
/// This file, not anything the app stores, is the source of truth: change the port or regenerate the
/// API key in the web interface and the next read picks it up.
public struct SyncthingConfigFile: Sendable, Equatable {
    public var guiAddress: String
    public var usesTLS: Bool
    public var guiEnabled: Bool
    public var apiKey: String

    public enum ReadError: Error, Equatable, Sendable {
        case missing
        case malformed(String)
    }

    /// Syncthing's own default on macOS.
    public static let defaultHome = URL.libraryDirectory.appending(path: "Application Support/Syncthing", directoryHint: .isDirectory)

    public static func url(inHome home: URL) -> URL { home.appending(path: "config.xml") }

    public init(home: URL) throws(ReadError) {
        guard let data = try? Data(contentsOf: Self.url(inHome: home)) else { throw .missing }
        try self.init(xml: data)
    }

    public init(xml: Data) throws(ReadError) {
        let root: XMLElement
        do {
            // This may come from a server. It must not get the contents of files on this Mac into the API key by naming
            // them in an external entity, because the key is sent back.
            guard let element = try XMLDocument(data: xml, options: .nodeLoadExternalEntitiesNever).rootElement() else { throw ReadError.malformed("no root element") }
            root = element
        } catch { throw .malformed(error.localizedDescription) }
        guard let gui = root.elements(forName: "gui").first else { throw .malformed("no <gui> section") }
        guiAddress = gui.elements(forName: "address").first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        usesTLS = gui.attribute(forName: "tls")?.stringValue == "true"
        guiEnabled = gui.attribute(forName: "enabled")?.stringValue != "false"
        apiKey = gui.elements(forName: "apikey").first?.stringValue ?? ""
    }

    /// `nil` when the web interface is turned off or only listens on a Unix socket.
    public var endpoint: SyncthingEndpoint? {
        guard guiEnabled, let (host, port) = Self.split(guiAddress) else { return nil }
        // A wildcard address means "every interface", loopback included.
        let reachable = switch host {
        case "", "0.0.0.0", "*": "127.0.0.1"
        case "::": "::1"
        default: host
        }
        var components = URLComponents()
        components.scheme = usesTLS ? "https" : "http"
        components.host = reachable.contains(":") ? "[\(reachable)]" : reachable
        components.port = port
        return components.url.map { SyncthingEndpoint(url: $0, apiKey: apiKey) }
    }

    static func split(_ address: String) -> (host: String, port: Int)? {
        guard !address.hasPrefix("/"), !address.hasPrefix("unix:"), let colon = address.lastIndex(of: ":"),
              let port = Int(address[address.index(after: colon)...]), (1...65535).contains(port) else { return nil }
        let host = address[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return (host, port)
    }

    /// Returns `xml` with a different GUI address and every other byte untouched. Only safe while the
    /// daemon is stopped, because a running one rewrites the file from memory.
    public static func replacingGUIAddress(in xml: Data, with address: String) throws(ReadError) -> Data {
        _ = try SyncthingConfigFile(xml: xml) // Refuse to edit something Syncthing itself couldn't read.
        var text = String(decoding: xml, as: UTF8.self)
        guard let open = text.range(of: "<gui[ >]", options: .regularExpression),
              let close = text.range(of: "</gui>", range: open.upperBound..<text.endIndex),
              let element = text.range(of: "<address>[^<]*</address>", options: .regularExpression, range: open.upperBound..<close.lowerBound)
        else { throw .malformed("no <gui> address") }
        text.replaceSubrange(element, with: "<address>\(address)</address>")
        return Data(text.utf8)
    }
}
