import Foundation

/// One run of the setup script on the server: sends it, follows what it reports, and turns that into
/// events.
struct Conversation {
    let target: SSHTarget
    let report: @Sendable (ServerSetupEvent) -> Void

    private var facts: [String: String] = [:]
    private var step = ServerSetupStep.connect
    /// Of the most recently completed step. Held back until something follows, see `finish()`.
    private var completion: ServerSetupEvent?
    private var failure: ServerSetupError?
    private var hasStarted = false
    private var isComplete = false
    /// What ssh and the server said, to explain an unexpected end.
    private var messages: [String] = []
    private var lastLine: String?

    init(target: SSHTarget, report: @escaping @Sendable (ServerSetupEvent) -> Void) {
        self.target = target
        self.report = report
    }

    /// Returns what the script found out. The completion of the last step isn't reported yet.
    mutating func run(_ action: RemoteScript.Action, with ssh: SSHClient,
                      release lookUp: @escaping @Sendable () async -> LinuxRelease) async throws(ServerSetupError) -> [String: String] {
        report(.began(.connect))
        let mark = RemoteMessage.randomMark()
        let process = try ssh.connect(to: target)
        let release = Task { await lookUp() }
        // Logging in may take as long as the user needs to find the password, and until then ssh won't
        // take the script. Meanwhile, its messages have to be read.
        let sender = Task {
            let script = RemoteScript(action: action, release: await release.value, mark: mark)
            guard !Task.isCancelled else { return }
            _ = await process.send(Data(script.text.utf8))
        }
        defer {
            release.cancel()
            sender.cancel()
            process.terminate()
        }

        await withTaskCancellationHandler {
            for await output in process.output {
                switch output {
                case .diagnostic(let line):
                    guard let line = RemoteMessage.printable(line) else { continue }
                    messages.append(line)
                    report(.log(line))
                case .line(let line):
                    let (noise, message) = RemoteMessage.parse(line, mark: mark)
                    if let noise {
                        lastLine = noise
                        report(.log(noise))
                    }
                    if case .send(let platform) = message {
                        await deliver(platform, of: await release.value, to: process)
                    } else if let message {
                        handle(message)
                    }
                }
            }
        } onCancel: {
            process.terminate()
        }

        if Task.isCancelled { throw .cancelled }
        if let failure { throw failure }
        // The user turned down one of ssh's questions, so the askpass program put an end to it.
        if process.wasTerminated { throw .cancelled }
        guard isComplete else { throw unexpectedEnd(status: process.exitStatus) }
        return facts
    }

    /// Reports the completion of the last step.
    mutating func finish() {
        if let completion { report(completion) }
        completion = nil
    }

    private mutating func handle(_ message: RemoteMessage) {
        hasStarted = true
        switch message {
        case .began(let next):
            finish()
            step = next
            // The first one was reported before there was a connection.
            if next != .connect { report(.began(next)) }
        case .finished(let step, let detail): completion = .finished(step, detail: detail.isEmpty ? nil : detail)
        case .warning(let text): report(.warning(text))
        case .fact(let name, let value): facts[name] = value
        case .failed(let kind, let message): failure = failure ?? error(kind, message)
        case .end: isComplete = true
        case .alive, .send: break
        }
    }

    /// Fetches Syncthing on this Mac and passes it on, for a server that can't download it.
    private mutating func deliver(_ platform: String, of release: LinuxRelease, to process: ChildProcess) async {
        do throws(ServerSetupError) {
            report(.log("Downloading Syncthing \(release.version) on this Mac instead."))
            let archive = try await release.download(platform)
            let megabyte = 1 << 20
            let total = (archive.count + megabyte - 1) / megabyte
            for part in 0..<total {
                if part % 4 == 0 { report(.log("Sending it to the server: \(part) of \(total) MB")) }
                // If the server is gone, the reason will turn up in the output.
                guard await process.send(archive[(part * megabyte)..<min((part + 1) * megabyte, archive.count)]) else { return }
            }
            process.finishSending()
        } catch {
            failure = error
            process.terminate()
        }
    }

    /// The kinds of failure the script knows.
    private func error(_ kind: String, _ message: String) -> ServerSetupError {
        switch kind {
        case "system": .unsupportedSystem(message)
        case "tool": .missingTool(message)
        case "download": .downloadFailed(message)
        case "checksum": .checksumMismatch
        case "space": .notEnoughSpace
        case "service": .serviceFailed(message)
        default: .failed(step: step, message: message)
        }
    }

    /// The connection ended although the script had more to say.
    private func unexpectedEnd(status: Int32) -> ServerSetupError {
        guard hasStarted else { return SSHFailure.error(status: status, messages: messages, answer: lastLine, target: target) }
        return .failed(step: step, message: status == 255
            ? "The connection to the server was lost. Try again: the setup continues where it stopped."
            : "The setup stopped unexpectedly.\(lastLine.map { " The last thing the server said: \($0)" } ?? "")")
    }
}
