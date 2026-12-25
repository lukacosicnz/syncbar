import Foundation

/// A running program whose output arrives line by line and whose input stays open.
///
/// `ssh` may sit there for minutes while somebody looks for a password, so nothing here blocks a thread
/// of the concurrency runtime.
final class ChildProcess: Sendable {
    enum Output: Sendable, Equatable {
        case line(String)
        /// From the error output. For `ssh`, that's its own messages: the script sends all of its output,
        /// errors included, the normal way.
        case diagnostic(String)
    }

    /// Ends when the program has exited and everything it printed has been delivered.
    let output: AsyncStream<Output>
    private let process: Process
    private let input: FileHandle
    private let inputQueue = DispatchQueue(label: "ServerSetup.ChildProcess.input")
    /// Leaves once for the exit and once for each of the two pipes.
    private let pending = DispatchGroup()

    init(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil) throws {
        let (input, output, errors) = (Pipe(), Pipe(), Pipe())
        process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        self.input = input.fileHandleForWriting
        // Writing to a program that's gone must be an error, not the signal that ends the whole app.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        let (stream, continuation) = AsyncStream.makeStream(of: Output.self)
        self.output = stream
        let queue = DispatchQueue(label: "ServerSetup.ChildProcess.output")
        for _ in 0..<3 { pending.enter() }
        let readers = [
            Self.read(output.fileHandleForReading, on: queue, finished: pending) { continuation.yield(.line($0)) },
            Self.read(errors.fileHandleForReading, on: queue, finished: pending) { continuation.yield(.diagnostic($0)) },
        ]
        pending.notify(queue: queue) { continuation.finish() }
        process.terminationHandler = { [pending] _ in
            pending.leave()
            // Something ssh started, like a ProxyCommand, can outlive it and hold on to the pipes.
            queue.asyncAfter(deadline: .now() + 2) { readers.forEach { $0.close(flags: .stop) } }
        }
        do {
            try process.run()
        } catch {
            readers.forEach { $0.close(flags: .stop) }
            pending.leave()
            throw error
        }
    }

    var isRunning: Bool { process.isRunning }
    /// Only valid once `output` has ended.
    var exitStatus: Int32 { process.terminationStatus }
    /// Whether it was told to stop rather than ending by itself. Also only valid at the end.
    var wasTerminated: Bool { process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGTERM }

    /// Returns when the program has taken all of it, or `false` if it doesn't read any more.
    func send(_ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            inputQueue.async { [input] in
                continuation.resume(returning: (try? input.write(contentsOf: data)) != nil)
            }
        }
    }

    func finishSending() {
        inputQueue.async { [input] in try? input.close() }
    }

    /// Safe to call at any time and more than once.
    func terminate() {
        guard process.isRunning else { return }
        process.terminate()
        // Reaches a shell that's about to wait for more input and would only notice the signal afterwards.
        finishSending()
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [process] in
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    /// Waits for the exit, even in a task that's been cancelled.
    func ended() async {
        await withCheckedContinuation { continuation in whenEnded { continuation.resume() } }
    }

    func whenEnded(_ action: @escaping @Sendable () -> Void) { pending.notify(queue: .global(), execute: action) }

    private static func read(_ handle: FileHandle, on queue: DispatchQueue, finished: DispatchGroup,
                             line: @escaping @Sendable (String) -> Void) -> DispatchIO {
        // Only touched on `queue`.
        nonisolated(unsafe) var buffer = LineBuffer()
        let channel = DispatchIO(type: .stream, fileDescriptor: handle.fileDescriptor, queue: queue) { _ in try? handle.close() }
        channel.setLimit(lowWater: 1)
        channel.read(offset: 0, length: .max, queue: queue) { done, data, _ in
            if let data { buffer.append(data).forEach(line) }
            guard done else { return }
            if let rest = buffer.rest() { line(rest) }
            finished.leave()
        }
        return channel
    }
}

extension ChildProcess {
    /// Runs something short to the end. `nil` if it couldn't be started or took too long.
    static func result(of executable: URL, _ arguments: [String], timeout: Duration = .seconds(10)) async -> (status: Int32, lines: [String])? {
        guard let process = try? ChildProcess(executable, arguments) else { return nil }
        process.finishSending()
        let timer = Task {
            try await Task.sleep(for: timeout)
            process.terminate()
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            var lines: [String] = []
            for await case .line(let line) in process.output { lines.append(line) }
            await process.ended()
            // What it printed until it was stopped is only a part, and nobody could tell.
            return process.process.terminationReason == .exit ? (process.exitStatus, lines) : nil
        } onCancel: {
            process.terminate()
        }
    }
}

/// Cuts a stream of bytes into lines, however it was split up on the way.
struct LineBuffer {
    private var pending = Data()

    mutating func append(_ bytes: some Collection<UInt8>) -> [String] {
        pending.append(contentsOf: bytes)
        guard let last = pending.lastIndex(of: UInt8(ascii: "\n")) else { return [] }
        let complete = pending[..<last]
        pending = Data(pending[pending.index(after: last)...])
        return complete.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map(Self.text)
    }

    /// What's left at the end without a final line break.
    mutating func rest() -> String? {
        defer { pending = Data() }
        return pending.isEmpty ? nil : Self.text(pending)
    }

    private static func text(_ bytes: Data) -> String {
        String(decoding: bytes.last == UInt8(ascii: "\r") ? bytes.dropLast() : bytes, as: UTF8.self)
    }
}
