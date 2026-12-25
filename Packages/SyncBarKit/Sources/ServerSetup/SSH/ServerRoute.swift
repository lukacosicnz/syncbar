import Foundation

/// Where a server is on the network, and how Syncthing on this Mac can get there.
struct ServerRoute: Sendable, Equatable {
    /// `nil` if there's no address that makes sense for anything but ssh.
    var host: String?

    /// Reads the output of `ssh -G`.
    init(sshConfiguration lines: [String]) {
        let settings = Dictionary(lines.compactMap { line -> (String, String)? in
            guard let space = line.firstIndex(of: " ") else { return nil }
            return (line[..<space].lowercased(), String(line[line.index(after: space)...]))
        }, uniquingKeysWith: { first, _ in first })

        // Syncthing can't use ssh's detours, and behind one the name often means nothing on this Mac.
        let isProxied = ["proxyjump", "proxycommand"].contains { settings[$0].map { $0 != "none" } ?? false }
        guard !isProxied, let name = settings["hostname"]?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), !name.isEmpty,
              // A virtual machine or a tunnel on this Mac. Syncthing would find itself there.
              name != "localhost", name != "::1", !name.hasPrefix("127.") else { return }
        host = name
    }

    /// Best first. Syncthing tries them all, so an address that doesn't work now may still be useful
    /// later, for example at home or once the firewall is open.
    func addresses(tcp: Int?, quic: Int?) -> [String] {
        guard let host else { return ["dynamic"] }
        let name = host.contains(":") ? "[\(host.replacing("%", with: "%25"))]" : host
        return [tcp.map { "tcp://\(name):\($0)" }, quic.map { "quic://\(name):\($0)" }, "dynamic"].compactMap { $0 }
    }

    /// Can this Mac open a connection to the port? Tries again for a moment if the port is closed, because
    /// Syncthing may not have got round to opening it yet.
    func reaches(port: Int) async -> Bool {
        guard let host else { return false }
        for attempt in 0..<3 {
            let start = ContinuousClock.now
            let netcat = await ChildProcess.result(of: URL(filePath: "/usr/bin/nc"), ["-z", "-G", "4", "-w", "4", "--", host, "\(port)"])
            if netcat?.status == 0 { return true }
            guard attempt < 2, ContinuousClock.now - start < .seconds(1), (try? await Task.sleep(for: .seconds(1))) != nil else { break }
        }
        return false
    }

    /// What to do if it doesn't. `firewall` is the one the script found on the server, if any.
    static func firewallAdvice(tcp: Int, quic: Int, firewall: String?, isRoot: Bool) -> String {
        let sudo = isRoot ? "" : "sudo "
        let command = switch firewall {
        case "ufw": "\(sudo)ufw allow \(tcp)/tcp && \(sudo)ufw allow \(quic)/udp"
        case "firewalld": "\(sudo)firewall-cmd --permanent --add-port=\(tcp)/tcp --add-port=\(quic)/udp && \(sudo)firewall-cmd --reload"
        default: String?.none
        }
        let problem = "This Mac can’t reach port \(tcp) on the server, so a firewall is probably in the way. Syncing works anyway, but through a relay, which is slower."
        return if let command {
            "\(problem) To open the port, run this on the server: \(command)"
        } else {
            "\(problem) Open port \(tcp) for TCP and port \(quic) for UDP in the firewall of your hosting provider or router."
        }
    }
}
