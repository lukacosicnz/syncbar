import Foundation

/// One run of a command line tool.
struct Command: Sendable, Equatable {
    var program: String
    var arguments: [String]
    /// Generous: this only exists so that a tool that is truly stuck can't hang the app with it.
    var timeout: TimeInterval = 30

    struct Output: Sendable, Equatable {
        /// The exit code, or 128 plus the signal number for a tool that was killed, like a shell reports it.
        var status: Int32
        /// Everything the tool printed, normal output and errors in the order they were written.
        var text: String
        var succeeded: Bool { status == 0 }
    }
}

typealias CommandRunner = @Sendable (Command) async -> Command.Output

extension Command {
    /// What shells report for a program that can't be started.
    static let cannotRun: Int32 = 127

    /// Runs the tool to completion.
    ///
    /// Task cancellation is ignored on purpose. Someone closing a window must not kill the very command
    /// that was about to bring the daemon back.
    static func run(_ command: Command) async -> Output {
        await withCheckedContinuation { continuation in
            // Waiting blocks a thread, which Swift's own small pool can't spare.
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: command.runBlocking()) }
        }
    }

    /// Syncthing is configured by dozens of ST… variables. One meant for a terminal session must not redirect our
    /// calls to another home.
    static func withoutSyncthingVariables(_ environment: [String: String]) -> [String: String] { environment.filter { !$0.key.hasPrefix("ST") } }

    private func runBlocking() -> Output {
        let process = Process()
        process.executableURL = URL(filePath: program)
        process.arguments = arguments
        process.environment = Self.withoutSyncthingVariables(ProcessInfo.processInfo.environment)
        process.standardInput = FileHandle.nullDevice
        // Both streams share one pipe. With two, a tool can fill the one nobody is reading and wait forever.
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return Output(status: Self.cannotRun, text: error.localizedDescription) }

        let pid = process.processIdentifier
        let watchdog = DispatchWorkItem { kill(pid, SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let output = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        exited.wait()
        watchdog.cancel()
        let status = process.terminationReason == .uncaughtSignal ? 128 + process.terminationStatus : process.terminationStatus
        return Output(status: status, text: String(decoding: output, as: UTF8.self))
    }
}
