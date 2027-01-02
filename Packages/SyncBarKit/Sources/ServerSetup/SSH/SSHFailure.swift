import Foundation

/// Works out why ssh gave up. It exits with 255 for every problem of its own, so the messages it leaves
/// behind are all there is to go by.
enum SSHFailure {
    /// Why there was no answer from the script, not even the first one.
    /// - Parameters:
    ///   - messages: What ssh printed.
    ///   - answer: The last line that came from the server.
    static func error(status: Int32, messages: [String], answer: String?, target: SSHTarget) -> ServerSetupError {
        if status == 255 { return error(from: messages, target: target) }
        // The login worked, but there was no shell to run the script.
        if messages.contains(where: { $0.contains("is not recognized") }) { return .unsupportedSystem("Windows") }
        let reply = (answer ?? messages.last).map { " It says: \($0)" } ?? ""
        return .failed(step: .connect, message: "The login worked, but the server doesn’t let this account run commands.\(reply)")
    }

    static func error(from messages: [String], target: SSHTarget) -> ServerSetupError {
        func first(_ texts: String...) -> String? {
            messages.first { message in texts.contains { message.localizedCaseInsensitiveContains($0) } }
        }

        // The order matters: a changed key also fails the verification, and a firewall can answer a
        // connection attempt with "Permission denied" too.
        if first("REMOTE HOST IDENTIFICATION HAS CHANGED") != nil { return .hostKeyChanged }
        if first("Host key verification failed") != nil { return .hostKeyRejected }
        if let message = first("Could not resolve hostname") {
            return .hostNotFound(name(in: message, after: "Could not resolve hostname ") ?? target.destination)
        }
        if first("hostname contains invalid characters") != nil { return .hostNotFound(target.destination) }
        if let message = first("connect to host", "Connection timed out", "Operation timed out", "not responding") { return .unreachable(reason(for: message)) }
        if first("Permission denied", "Too many authentication failures") != nil { return .loginFailed }
        if let message = first("no matching key exchange method", "no matching host key type", "no matching cipher", "no matching MAC") {
            return .failed(step: .connect, message: "The server only offers encryption that’s considered unsafe today. ssh says: \(message)")
        }
        if let message = first("Bad configuration option", "Bad owner or permissions", "missing argument") {
            return .failed(step: .connect, message: "There’s a mistake in your ssh configuration: \(message)")
        }
        // Behind a proxy, ssh doesn't know who it's talking to.
        if first("UNKNOWN port") != nil { return .unreachable("The jump host or proxy from your ssh configuration doesn’t connect to it.") }
        if first("Connection closed", "Connection reset", "closed by remote host", "Broken pipe") != nil {
            return .unreachable("It ended the connection before the login was complete. That happens if logging in takes too long, or after too many attempts.")
        }
        return .failed(step: .connect, message: messages.last.map { "ssh says: \($0)" } ?? "ssh ended without giving a reason.")
    }

    private static func reason(for message: String) -> String {
        if message.contains("refused") { return "Nothing answers SSH connections at this address and port." }
        if message.contains("timed out") || message.contains("not responding") { return "It didn’t answer in time." }
        if ["No route to host", "is unreachable", "is down"].contains(where: message.contains) { return "There’s no connection to its network." }
        return message.replacing("ssh: ", with: "")
    }

    private static func name(in message: String, after marker: String) -> String? {
        guard let start = message.range(of: marker)?.upperBound else { return nil }
        return message[start...].range(of: ": ").map { String(message[start..<$0.lowerBound]) }
    }
}
