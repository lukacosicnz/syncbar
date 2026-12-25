import Foundation

/// How `ssh` is called. Connecting is left to the one that comes with macOS, so everything people have
/// set up for it keeps working: aliases, keys, agents, jump hosts, hardware tokens.
struct SSHClient: Sendable {
    var executable = URL(filePath: "/usr/bin/ssh")
    /// Shows a dialog whenever ssh has a question: a password, a passphrase, a code, or whether to trust a
    /// server it hasn't seen before. Without it, ssh fails instead of asking.
    var askPassHelper: URL?
    var connectTimeout = 15
    /// `sh` reads the script from its input. That works with any login shell, even fish or csh.
    var remoteCommand = "sh -s"
    /// Come first, because ssh sticks to the first value it finds.
    var extraArguments: [String] = []

    /// Logs in and starts a shell that waits for a script.
    func connect(to target: SSHTarget) throws(ServerSetupError) -> ChildProcess {
        let options = Self.options + ["ConnectTimeout=\(connectTimeout)", "BatchMode=\(askPassHelper == nil ? "yes" : "no")"]
        let arguments = extraArguments + ["-T"] + options.flatMap { ["-o", $0] } + address(of: target) + [remoteCommand]
        let questions = URL.temporaryDirectory.appending(path: "SyncBar-login-\(UUID().uuidString)")
        do {
            let process = try ChildProcess(executable, arguments, environment: environment(ProcessInfo.processInfo.environment, questions: questions))
            process.whenEnded { try? FileManager.default.removeItem(at: questions) }
            return process
        } catch {
            throw .failed(step: .connect, message: "ssh couldn’t be started. \(error.localizedDescription)")
        }
    }

    /// Asks ssh where the target really is, after applying the user's configuration.
    func route(to target: SSHTarget) async -> ServerRoute {
        ServerRoute(sshConfiguration: await ChildProcess.result(of: executable, extraArguments + ["-G"] + address(of: target))?.lines ?? [])
    }

    private static let options = [
        // Notices within a minute if the server or the network is gone.
        "ServerAliveInterval=15", "ServerAliveCountMax=4",
        // An unknown server is a question for the user, whatever their configuration says.
        "StrictHostKeyChecking=ask",
        // A shared connection of the user's is welcome, but one of our own would linger in the background.
        "ControlMaster=no", "ControlPersist=no",
        // `SSHFailure` depends on what ssh has to say.
        "LogLevel=INFO",
        // Settings that make sense for a terminal session but would get in the way of this one.
        "RemoteCommand=none", "SessionType=default", "StdinNull=no", "ForkAfterAuthentication=no", "PermitLocalCommand=no",
        "ClearAllForwardings=yes", "ForwardAgent=no", "ForwardX11=no", "Tunnel=no", "EscapeChar=none",
    ]

    /// The double dash keeps anything after it from being taken for an option.
    private func address(of target: SSHTarget) -> [String] {
        (target.port.map { ["-p", "\($0)"] } ?? []) + ["--", target.destination]
    }

    /// - Parameter questions: where the helper notes what it was asked, see `SSHQuestion.isRepeated`.
    func environment(_ inherited: [String: String], questions: URL) -> [String: String] {
        // English messages, because that's what `SSHFailure` understands, but names in any script.
        var environment = inherited.filter { !$0.key.hasPrefix("LC_") }
        environment["LANG"] = "en_US.UTF-8"
        // Apps get a minimal PATH. A ProxyCommand from the user's configuration may need more.
        let path = (inherited["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        environment["PATH"] = (path + ["/opt/homebrew/bin", "/usr/local/bin"].filter { !path.contains($0) }).joined(separator: ":")
        if let askPassHelper {
            environment["SSH_ASKPASS"] = askPassHelper.path(percentEncoded: false)
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment["SYNCBAR_ASKPASS"] = questions.path(percentEncoded: false)
        }
        return environment
    }
}
