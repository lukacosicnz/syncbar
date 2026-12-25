import Foundation

/// Turns a host name or IP address into the addresses Syncthing expects.
enum ServerAddressInput {
    /// Empty input gives an empty list: Syncthing then looks for the server by itself. `nil` means that this
    /// can't be an address.
    static func addresses(_ input: String) -> [String]? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return [] }
        // The address of the web interface names the right machine, just not the right port.
        if let parts = URLComponents(string: text), ["http", "https", "ssh"].contains(parts.scheme?.lowercased()), let host = parts.host { text = host }
        guard let address = try? ServerAddress(parsing: text) else { return nil }
        // `dynamic` keeps working when the address changes.
        return address.urls + ["dynamic"]
    }
}
