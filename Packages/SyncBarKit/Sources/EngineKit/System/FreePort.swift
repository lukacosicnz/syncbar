import Foundation

enum FreePort {
    /// The next port up from Syncthing's usual 8384 that nobody uses. Staying close keeps it recognizable,
    /// and staying out of the range macOS hands out to outgoing connections keeps it free after a restart.
    static func find(avoiding taken: Int?, in range: ClosedRange<Int> = 8385...8484) -> Int? {
        range.first { $0 != taken && isFree($0) }
    }

    /// Asks for the port on every interface, IPv4 and IPv6. A program listening on just one of them would
    /// still get in the way, because Syncthing and the browser may disagree about what `localhost` means.
    static func isFree(_ port: Int) -> Bool {
        guard let port = in_port_t(exactly: port) else { return false }
        var v4 = sockaddr_in()
        v4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        v4.sin_family = sa_family_t(AF_INET)
        v4.sin_port = port.bigEndian
        var v6 = sockaddr_in6()
        v6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        v6.sin6_family = sa_family_t(AF_INET6)
        v6.sin6_port = port.bigEndian
        return canBind(AF_INET, &v4) && canBind(AF_INET6, &v6)
    }

    private static func canBind<Address>(_ family: Int32, _ address: inout Address) -> Bool {
        let descriptor = socket(family, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return true } // No IPv6 on this Mac: nothing to collide with.
        defer { close(descriptor) }
        var on: Int32 = 1
        // SO_REUSEADDR stays off: with it, a port that somebody else has on one interface looks free.
        if family == AF_INET6 { setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size)) }
        let size = socklen_t(MemoryLayout<Address>.size)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, size) }
        } == 0
    }
}
