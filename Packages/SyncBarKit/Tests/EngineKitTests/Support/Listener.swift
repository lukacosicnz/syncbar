import Foundation
import Testing

/// Occupies a port the way Go programs do: on a single address, with SO_REUSEADDR.
final class Listener: Sendable {
    let port: Int
    private let descriptor: Int32

    /// Without a `port` the system picks one.
    init(on host: String, port: Int = 0) throws {
        var hints = addrinfo()
        hints.ai_family = host.contains(":") ? AF_INET6 : AF_INET
        hints.ai_socktype = SOCK_STREAM
        var info: UnsafeMutablePointer<addrinfo>?
        try #require(getaddrinfo(host, String(port), &hints, &info) == 0)
        defer { freeaddrinfo(info) }
        let address = try #require(info?.pointee)

        let descriptor = socket(address.ai_family, SOCK_STREAM, 0)
        self.descriptor = descriptor
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        try #require(bind(descriptor, address.ai_addr, address.ai_addrlen) == 0 && listen(descriptor, 1) == 0)

        var bound = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        self.port = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(descriptor, $0, &length) }
            // The port sits at the same place for both families.
            return $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { Int(UInt16(bigEndian: $0.pointee.sin_port)) }
        }
    }

    func close() { Darwin.close(descriptor) }
}
