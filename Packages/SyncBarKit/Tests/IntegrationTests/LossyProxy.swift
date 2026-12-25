import Foundation

/// Passes connections on to a node, until it's told to lose them: the side that made them hears that they are gone, the
/// node doesn't. That's what it looks like when a Mac changes networks.
final class LossyProxy: @unchecked Sendable {
    let port: Int
    var address: String { "tcp://127.0.0.1:\(port)" }
    private let listener: Int32
    private let lock = NSLock()
    private var pairs: [(near: Int32, far: Int32)] = []
    private var lost: Set<Int32> = []

    init(to target: Int) {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        self.listener = listener
        var address = Self.address(0), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        port = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(listener, $0, length)
                _ = getsockname(listener, $0, &length)
            }
            return Int(UInt16(bigEndian: pointer.pointee.sin_port))
        }
        listen(listener, 16)
        Thread.detachNewThread { [weak self] in
            while case let near = accept(listener, nil, nil), near >= 0 {
                let far = socket(AF_INET, SOCK_STREAM, 0)
                var address = Self.address(target)
                let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(far, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
                guard result == 0, let self else {
                    close(near)
                    close(far)
                    continue
                }
                for descriptor in [near, far] {
                    var isOn: Int32 = 1
                    setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &isOn, socklen_t(MemoryLayout<Int32>.size))
                }
                self.lock.withLock { self.pairs.append((near, far)) }
                self.pass(from: near, to: far)
                self.pass(from: far, to: near)
            }
        }
    }

    /// New connections work.
    func loseConnections() {
        lock.withLock {
            for (near, far) in pairs {
                lost.insert(far)
                shutdown(near, SHUT_RDWR)
            }
            pairs = []
        }
    }

    func stop() {
        shutdown(listener, SHUT_RDWR)
        close(listener)
        lock.withLock { for descriptor in lost.union(pairs.flatMap { [$0.near, $0.far] }) { shutdown(descriptor, SHUT_RDWR) } }
    }

    private func pass(from source: Int32, to destination: Int32) {
        Thread.detachNewThread { [self] in
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let count = read(source, &buffer, buffer.count), count > 0 {
                // What the node still sends goes nowhere.
                var sent = 0
                while sent < count, case let part = buffer.withUnsafeBytes({ write(destination, $0.baseAddress! + sent, count - sent) }), part > 0 { sent += part }
            }
            if lock.withLock({ !lost.contains(destination) }) { shutdown(destination, SHUT_RDWR) }
        }
    }

    private static func address(_ port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = in_port_t(port).bigEndian
        return address
    }
}
