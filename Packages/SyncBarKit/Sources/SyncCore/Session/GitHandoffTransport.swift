import Darwin
import Foundation
import ServerSetup
import Synchronization

/// Runs the same trusted helper on either side. Only fixed arguments reach the remote login shell.
/// Both the source and its JSON input travel through stdin, never process arguments or files in the share.
struct GitHandoffTransport: Sendable {
    private static let reader = #"import base64,sys;line=sys.stdin.buffer.readline();exec(base64.b64decode(line[:-1],validate=True) if line.endswith(b"\n") else sys.exit(1))"#
    fileprivate static let sentinel = #"python3 -I -c 'import sys; print("OK", flush=True); sys.stdin.read()'"#
    private static let tooLarge = ActionError("This Git transfer is too large for SyncBar. Check both repositories before continuing.")
    private static let interrupted = ActionError("Git handoff was interrupted. Check both repositories before continuing.")
    private static let noPython = ActionError("Couldn’t start Git handoff. Check that Python 3.9 or later and Git are available on both devices.")
    private static let timedOut = ActionError("Git handoff timed out. Check the connection and both repositories before retrying.")
    private static let sshFailed = ActionError("SSH couldn’t complete the handoff. Check the connection, trusted host key and SSH login before retrying.", isConnectionLoss: true)

    private static let maxMetaFrame = 16 * 1024 * 1024
    private static let maxDataFrame = 2 * 1024 * 1024

    struct StreamResult: Sendable {
        let senderHeader: Data
        let senderTrailer: Data?
        let receiverResponse: Data?
        let packBytes: Int64
    }

    static func closeConnections() async {
        await SSHMuxPool.shared.closeAll()
    }

    static func run(script: String, request: Data, on target: SSHTarget?, timeout: Duration = .seconds(120)) async throws -> Data {
        try await run(script: script, request: request, on: target, timeout: timeout, maximumBytes: 128 * 1024 * 1024)
    }

    static func command(on target: SSHTarget?) throws -> (program: String, arguments: [String]) {
        try command(on: target, controlSocket: nil)
    }

    static func command(on target: SSHTarget?, controlSocket: String?) throws -> (program: String, arguments: [String]) {
        guard let target else { return ("/usr/bin/python3", ["-I", "-X", "utf8", "-c", reader]) }
        let endpoint = try parseEndpoint(target)
        let options = sshOptions(controlPath: controlSocket ?? "none", master: false)
        let port = endpoint.port.map { ["-p", String($0)] } ?? []
        let arguments = ["-T"] + options.flatMap { ["-o", $0] } + port
        return ("/usr/bin/ssh", arguments + ["--", endpoint.destination, "python3 -I -X utf8 -c '\(reader)'"])
    }

    fileprivate struct Endpoint: Hashable, Sendable {
        let destination: String
        let port: Int?
    }

    fileprivate static func parseEndpoint(_ target: SSHTarget) throws -> Endpoint {
        guard let address = SSHTarget(parsing: target.destination),
              address.destination.wholeMatch(of: /[a-zA-Z0-9@.:_+%-]+/) != nil else {
            throw ActionError("Check the server’s SSH address and port in Settings.")
        }
        let port = target.port ?? address.port
        if let port, !(1...65535).contains(port) {
            throw ActionError("Check the server’s SSH address and port in Settings.")
        }
        return Endpoint(destination: address.destination, port: port)
    }

    fileprivate static func sshOptions(controlPath: String, master: Bool) -> [String] {
        [
            "BatchMode=yes", "StrictHostKeyChecking=yes", "ConnectTimeout=15", "ServerAliveInterval=15", "ServerAliveCountMax=3",
            "ControlPath=\(controlPath)", "ControlMaster=\(master ? "yes" : "no")", "ControlPersist=no",
            "RemoteCommand=none", "SessionType=default",
            "StdinNull=no", "ForkAfterAuthentication=no", "PermitLocalCommand=no", "ClearAllForwardings=yes",
            "ForwardAgent=no", "ForwardX11=no", "Tunnel=no", "EscapeChar=none",
        ]
    }

    fileprivate static func makeEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["SSH_ASKPASS_REQUIRE"] = "never"
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
        return environment
    }

    fileprivate static func makeProcess(_ command: (program: String, arguments: [String])) -> Process {
        let process = Process()
        process.executableURL = URL(filePath: command.program)
        process.arguments = command.arguments
        process.currentDirectoryURL = URL(filePath: "/")
        process.environment = makeEnvironment()
        return process
    }

    private static let mutatingActions: Set<String> = [
        "apply", "deleteBranch", "deleteMergedBranches", "seedPublish", "seedReuse", "seedPrepareStream", "receivePack",
    ]

    private static func isIdempotentRequest(_ request: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: request) else { return false }
        if json is [Any] { return true }
        guard let dict = json as? [String: Any], let action = dict["action"] as? String else { return false }
        return !mutatingActions.contains(action)
    }

    static func run(script: String, request: Data, on target: SSHTarget?, timeout: Duration, maximumBytes: Int) async throws -> Data {
        try Task.checkCancellation()
        guard request.count <= maximumBytes, script.utf8.count <= maximumBytes else { throw tooLarge }
        let direct = try command(on: target, controlSocket: nil)
        let allowMuxRetry = isIdempotentRequest(request)
        if let target {
            if let lease = await SSHMuxPool.shared.acquire(target) {
                let muxed = try command(on: target, controlSocket: lease.socket)
                do {
                    let data = try await runCommand(muxed, script: script, request: request, timeout: timeout,
                                                    maximumBytes: maximumBytes, allowMuxRetry: allowMuxRetry)
                    await SSHMuxPool.shared.release(lease, failed: false)
                    return data
                } catch is MultiplexRetry {
                    await SSHMuxPool.shared.release(lease, failed: true)
                    // Fall through to one direct connection if the cached master dropped.
                } catch let error as ActionError where error == sshFailed {
                    await SSHMuxPool.shared.release(lease, failed: true)
                    throw error
                } catch {
                    await SSHMuxPool.shared.release(lease, failed: false)
                    throw error
                }
            }
        }
        return try await runCommand(direct, script: script, request: request, timeout: timeout,
                                    maximumBytes: maximumBytes, allowMuxRetry: false)
    }

    private struct MultiplexRetry: Error {}

    private static func runCommand(_ command: (program: String, arguments: [String]), script: String, request: Data,
                                   timeout: Duration, maximumBytes: Int, allowMuxRetry: Bool) async throws -> Data {
        let cancelled = Mutex(false)
        let isMuxed = allowMuxRetry && command.arguments.contains { $0.hasPrefix("ControlPath=") && $0 != "ControlPath=none" }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // The pipe pump can block while SSH connects. Keep it off the Swift concurrency pool.
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result {
                        let check = {
                            if cancelled.withLock({ $0 }) { throw CancellationError() }
                        }
                        try check()
                        var header = Data(script.utf8).base64EncodedData()
                        header.append(0x0a)
                        guard header.count <= maximumBytes - request.count else { throw tooLarge }
                        let process = makeProcess(command)
                        return try exchange(process, [header, request], timeout: timeout, maximumBytes: maximumBytes,
                                            isMuxed: isMuxed, check: check)
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    /// Runs a framed helper request that may emit periodic 'H' heartbeat frames before returning one 'M' JSON payload.
    static func runFramed(script: String, request: Data, on target: SSHTarget?, idleTimeout: Duration = .seconds(180)) async throws -> Data {
        try Task.checkCancellation()
        guard request.count <= maxMetaFrame else { throw tooLarge }
        let direct = try command(on: target, controlSocket: nil)
        let allowMuxRetry = isIdempotentRequest(request)
        if let target, let lease = await SSHMuxPool.shared.acquire(target) {
            let muxed = try command(on: target, controlSocket: lease.socket)
            do {
                let data = try await runFramedCommand(muxed, script: script, request: request,
                                                      idleTimeout: idleTimeout, isMuxed: allowMuxRetry)
                await SSHMuxPool.shared.release(lease, failed: false)
                return data
            } catch is MultiplexRetry {
                await SSHMuxPool.shared.release(lease, failed: true)
            } catch let error as ActionError where error == sshFailed {
                await SSHMuxPool.shared.release(lease, failed: true)
                throw error
            } catch {
                await SSHMuxPool.shared.release(lease, failed: false)
                throw error
            }
        }
        return try await runFramedCommand(direct, script: script, request: request, idleTimeout: idleTimeout, isMuxed: false)
    }

    private static func runFramedCommand(_ command: (program: String, arguments: [String]), script: String, request: Data,
                                         idleTimeout: Duration, isMuxed: Bool) async throws -> Data {
        let cancelled = Mutex(false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result {
                        let check = {
                            if cancelled.withLock({ $0 }) { throw CancellationError() }
                        }
                        try check()
                        var header = Data(script.utf8).base64EncodedData()
                        header.append(0x0a)
                        let framedRequest = encodeFrame(kind: 0x4d, payload: request) // 'M'
                        let process = makeProcess(command)
                        return try exchangeFramed(process, [header, framedRequest], idleTimeout: idleTimeout, isMuxed: isMuxed, check: check)
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    /// Streams raw Git pack frames directly from sender to receiver with O(1) memory, zero base64 overhead,
    /// backpressure, and heartbeat-driven idle timeouts.
    static func stream(
        script: String,
        senderRequest: Data,
        from senderTarget: SSHTarget?,
        makeReceiverRequest: @escaping @Sendable (Data) throws -> Data?,
        to receiverTarget: SSHTarget?,
        idleTimeout: Duration = .seconds(180)
    ) async throws -> StreamResult {
        try Task.checkCancellation()
        guard senderRequest.count <= maxMetaFrame else { throw tooLarge }
        var senderLease = senderTarget != nil ? await SSHMuxPool.shared.acquire(senderTarget!) : nil
        var receiverLease = receiverTarget != nil ? await SSHMuxPool.shared.acquire(receiverTarget!) : nil
        let senderCmd = try command(on: senderTarget, controlSocket: senderLease?.socket)
        let receiverCmd = try command(on: receiverTarget, controlSocket: receiverLease?.socket)

        do {
            let result = try await runStream(
                script: script,
                senderCmd: senderCmd,
                senderRequest: senderRequest,
                senderMuxed: senderLease != nil,
                makeReceiverRequest: makeReceiverRequest,
                receiverCmd: receiverCmd,
                receiverMuxed: receiverLease != nil,
                idleTimeout: idleTimeout
            )
            if let lease = senderLease { senderLease = nil; await SSHMuxPool.shared.release(lease, failed: false) }
            if let lease = receiverLease { receiverLease = nil; await SSHMuxPool.shared.release(lease, failed: false) }
            return result
        } catch let error as StreamMuxRetry {
            // Release failed mux leases before running the direct retry so concurrent
            // callers immediately stop reusing the dead master.
            if let lease = senderLease { senderLease = nil; await SSHMuxPool.shared.release(lease, failed: error.sender) }
            if let lease = receiverLease { receiverLease = nil; await SSHMuxPool.shared.release(lease, failed: error.receiver) }
            // Retry once with direct connections if a mux master dropped before transfer began.
            let directSender = try command(on: senderTarget, controlSocket: nil)
            let directReceiver = try command(on: receiverTarget, controlSocket: nil)
            return try await runStream(
                script: script,
                senderCmd: directSender,
                senderRequest: senderRequest,
                senderMuxed: false,
                makeReceiverRequest: makeReceiverRequest,
                receiverCmd: directReceiver,
                receiverMuxed: false,
                idleTimeout: idleTimeout
            )
        } catch {
            if let lease = senderLease { senderLease = nil; await SSHMuxPool.shared.release(lease, failed: false) }
            if let lease = receiverLease { receiverLease = nil; await SSHMuxPool.shared.release(lease, failed: false) }
            throw error
        }
    }

    private struct StreamMuxRetry: Error {
        let sender: Bool
        let receiver: Bool
    }

    private static func runStream(
        script: String,
        senderCmd: (program: String, arguments: [String]),
        senderRequest: Data,
        senderMuxed: Bool,
        makeReceiverRequest: @escaping @Sendable (Data) throws -> Data?,
        receiverCmd: (program: String, arguments: [String]),
        receiverMuxed: Bool,
        idleTimeout: Duration
    ) async throws -> StreamResult {
        let cancelled = Mutex(false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result {
                        let check = {
                            if cancelled.withLock({ $0 }) { throw CancellationError() }
                        }
                        try check()
                        var scriptHeader = Data(script.utf8).base64EncodedData()
                        scriptHeader.append(0x0a)
                        return try pumpStream(
                            scriptHeader: scriptHeader,
                            senderCmd: senderCmd,
                            senderRequest: senderRequest,
                            senderMuxed: senderMuxed,
                            makeReceiverRequest: makeReceiverRequest,
                            receiverCmd: receiverCmd,
                            receiverMuxed: receiverMuxed,
                            idleTimeout: idleTimeout,
                            check: check
                        )
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    // MARK: Frame helpers

    private static func encodeFrame(kind: UInt8, payload: Data = Data()) -> Data {
        var frame = Data(capacity: 5 + payload.count)
        frame.append(kind)
        var length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }

    private struct FrameDecoder {
        private var buffer = Data()
        private var cursor = 0

        mutating func append(_ bytes: UnsafeBufferPointer<UInt8>) {
            buffer.append(bytes)
        }

        mutating func nextFrame() throws -> (kind: UInt8, payload: Data)? {
            let available = buffer.count - cursor
            guard available >= 5 else { return nil }
            let kind = buffer[buffer.startIndex + cursor]
            let b0 = UInt32(buffer[buffer.startIndex + cursor + 1])
            let b1 = UInt32(buffer[buffer.startIndex + cursor + 2])
            let b2 = UInt32(buffer[buffer.startIndex + cursor + 3])
            let b3 = UInt32(buffer[buffer.startIndex + cursor + 4])
            let length = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
            switch kind {
            case 0x4d: guard length <= maxMetaFrame else { throw interrupted } // 'M'
            case 0x44: guard length <= maxDataFrame else { throw interrupted } // 'D'
            case 0x48, 0x45: guard length == 0 else { throw interrupted } // 'H', 'E'
            default: throw interrupted
            }
            guard available >= 5 + length else { return nil }
            let start = buffer.startIndex + cursor + 5
            let payload = length > 0 ? Data(buffer[start..<(start + length)]) : Data()
            cursor += 5 + length
            if cursor == buffer.count {
                buffer.removeAll(keepingCapacity: true)
                cursor = 0
            } else if cursor >= 64 * 1024 {
                buffer.removeFirst(cursor)
                cursor = 0
            }
            return (kind, payload)
        }

        var hasTrailingBytes: Bool { cursor < buffer.count }
    }

    private static func terminateLater(_ process: Process) {
        if process.isRunning {
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }

    private static func waitForExit(_ process: Process, within limit: Duration, check: () throws -> Void) throws {
        let deadline = ContinuousClock.now + limit
        while process.isRunning {
            try check()
            if .now >= deadline { throw timedOut }
            usleep(10_000)
        }
    }

    private static func mapExitError(_ process: Process, isMuxed: Bool, retryError: @autoclosure () -> any Error) throws -> Never {
        guard process.terminationReason == .exit else { throw interrupted }
        switch process.terminationStatus {
        case 126, 127: throw noPython
        case 255:
            if isMuxed { throw retryError() }
            throw sshFailed
        default: throw interrupted
        }
    }

    /// Drain output while writing, including when the helper refuses a large request early. A descendant
    /// holding either pipe open can't prevent timeout or cancellation.
    private static func exchange(_ process: Process, _ input: [Data], timeout: Duration, maximumBytes: Int,
                                 isMuxed: Bool, check: () throws -> Void) throws -> Data {
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        // SSH and Python diagnostics could contain paths, code or credentials. Only use their exit status.
        process.standardError = FileHandle.nullDevice
        let writer = stdin.fileHandleForWriting, reader = stdout.fileHandleForReading
        defer { try? writer.close(); try? reader.close() }
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
              fcntl(writer.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw interrupted }
        do { try process.run() } catch { throw noPython }
        defer { terminateLater(process) }
        var pipes = [pollfd(fd: writer.fileDescriptor, events: Int16(POLLOUT), revents: 0),
                     pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)]
        var pending = input[...], offset = 0, output = Data()
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        let deadline = ContinuousClock.now + timeout
        while process.isRunning || pipes[1].fd >= 0 {
            try check()
            guard .now < deadline else { throw timedOut }
            if poll(&pipes, 2, 50) < 0 {
                if errno == EINTR { continue }
                throw interrupted
            }
            if pipes[0].revents != 0, let part = pending.first {
                let n = part.withUnsafeBytes { raw in
                    write(pipes[0].fd, raw.baseAddress?.advanced(by: offset), raw.count - offset)
                }
                if n >= 0 { offset += n }
                if offset == part.count { pending = pending.dropFirst(); offset = 0 }
                if pending.isEmpty || (n < 0 && errno != EINTR && errno != EAGAIN) {
                    pipes[0].fd = -1
                    try? writer.close()
                }
            }
            if pipes[1].revents != 0 {
                let n = read(pipes[1].fd, &bytes, bytes.count)
                if n == 0 { pipes[1].fd = -1 }
                else if n > 0 {
                    guard n <= maximumBytes - output.count else { throw tooLarge }
                    output.append(contentsOf: bytes.prefix(n))
                } else if errno != EINTR && errno != EAGAIN { throw interrupted }
            }
        }
        try check()
        guard process.terminationReason == .exit else { throw interrupted }
        if process.terminationStatus == 0 && pending.isEmpty && !output.isEmpty { return output }
        try mapExitError(process, isMuxed: isMuxed, retryError: MultiplexRetry())
    }

    private static func exchangeFramed(_ process: Process, _ input: [Data], idleTimeout: Duration,
                                       isMuxed: Bool, check: () throws -> Void) throws -> Data {
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let writer = stdin.fileHandleForWriting, reader = stdout.fileHandleForReading
        defer { try? writer.close(); try? reader.close() }
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
              fcntl(writer.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw interrupted }
        do { try process.run() } catch { throw noPython }
        defer { terminateLater(process) }

        var pipes = [pollfd(fd: writer.fileDescriptor, events: Int16(POLLOUT), revents: 0),
                     pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)]
        var pending = input[...], offset = 0
        var decoder = FrameDecoder()
        var response: Data?
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        var lastActivity = ContinuousClock.now

        while process.isRunning || pipes[1].fd >= 0 {
            try check()
            guard ContinuousClock.now - lastActivity < idleTimeout else { throw timedOut }
            if poll(&pipes, 2, 50) < 0 {
                if errno == EINTR { continue }
                throw interrupted
            }
            if pipes[0].revents != 0, let part = pending.first {
                let n = part.withUnsafeBytes { raw in
                    write(pipes[0].fd, raw.baseAddress?.advanced(by: offset), raw.count - offset)
                }
                if n > 0 { offset += n; lastActivity = .now }
                if offset == part.count { pending = pending.dropFirst(); offset = 0 }
                if pending.isEmpty || (n < 0 && errno != EINTR && errno != EAGAIN) {
                    pipes[0].fd = -1
                    try? writer.close()
                }
            }
            if pipes[1].revents != 0 {
                let n = read(pipes[1].fd, &bytes, bytes.count)
                if n == 0 {
                    pipes[1].fd = -1
                } else if n > 0 {
                    lastActivity = .now
                    bytes.withUnsafeBufferPointer { buf in
                        decoder.append(UnsafeBufferPointer(start: buf.baseAddress, count: n))
                    }
                    while let frame = try decoder.nextFrame() {
                        if frame.kind == 0x4d { response = frame.payload } // 'M'
                    }
                } else if errno != EINTR && errno != EAGAIN {
                    throw interrupted
                }
            }
        }
        try check()
        guard process.terminationReason == .exit else { throw interrupted }
        if process.terminationStatus == 0, pending.isEmpty, let response, !decoder.hasTrailingBytes {
            return response
        }
        try mapExitError(process, isMuxed: isMuxed, retryError: MultiplexRetry())
    }

    private static func pumpStream(
        scriptHeader: Data,
        senderCmd: (program: String, arguments: [String]),
        senderRequest: Data,
        senderMuxed: Bool,
        makeReceiverRequest: (Data) throws -> Data?,
        receiverCmd: (program: String, arguments: [String]),
        receiverMuxed: Bool,
        idleTimeout: Duration,
        check: () throws -> Void
    ) throws -> StreamResult {
        // Phase 1: Start sender and read until its initial 'M' header frame.
        let sender = makeProcess(senderCmd)
        let sIn = Pipe(), sOut = Pipe()
        sender.standardInput = sIn
        sender.standardOutput = sOut
        sender.standardError = FileHandle.nullDevice
        let sWriter = sIn.fileHandleForWriting, sReader = sOut.fileHandleForReading
        defer { try? sWriter.close(); try? sReader.close() }
        guard fcntl(sWriter.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
              fcntl(sWriter.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(sReader.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw interrupted }
        do { try sender.run() } catch { throw noPython }
        defer { terminateLater(sender) }

        var senderPending = [scriptHeader, encodeFrame(kind: 0x4d, payload: senderRequest)][...]
        var senderOffset = 0
        var senderDecoder = FrameDecoder()
        var senderHeader: Data?
        var senderEOF = false
        var scratch = [UInt8](repeating: 0, count: 64 * 1024)
        var lastActivity = ContinuousClock.now

        var p1 = [pollfd(fd: sWriter.fileDescriptor, events: Int16(POLLOUT), revents: 0),
                  pollfd(fd: sReader.fileDescriptor, events: Int16(POLLIN), revents: 0)]
        while senderHeader == nil && (sender.isRunning || p1[1].fd >= 0) {
            try check()
            guard ContinuousClock.now - lastActivity < idleTimeout else { throw timedOut }
            if poll(&p1, 2, 50) < 0 {
                if errno == EINTR { continue }
                throw interrupted
            }
            if p1[0].revents != 0, let part = senderPending.first {
                let n = part.withUnsafeBytes { raw in
                    write(p1[0].fd, raw.baseAddress?.advanced(by: senderOffset), raw.count - senderOffset)
                }
                if n > 0 { senderOffset += n; lastActivity = .now }
                if senderOffset == part.count { senderPending = senderPending.dropFirst(); senderOffset = 0 }
                if senderPending.isEmpty || (n < 0 && errno != EINTR && errno != EAGAIN) {
                    p1[0].fd = -1
                    try? sWriter.close()
                }
            }
            if p1[1].revents != 0 {
                let n = read(p1[1].fd, &scratch, scratch.count)
                if n == 0 {
                    p1[1].fd = -1
                    senderEOF = true
                } else if n > 0 {
                    lastActivity = .now
                    scratch.withUnsafeBufferPointer { buf in
                        senderDecoder.append(UnsafeBufferPointer(start: buf.baseAddress, count: n))
                    }
                    while let frame = try senderDecoder.nextFrame() {
                        if frame.kind == 0x4d {
                            senderHeader = frame.payload
                            break
                        } else if frame.kind != 0x48 {
                            throw interrupted
                        }
                    }
                } else if errno != EINTR && errno != EAGAIN {
                    throw interrupted
                }
            }
        }
        try check()
        guard let senderHeader else {
            try waitForExit(sender, within: .seconds(5), check: check)
            try mapExitError(sender, isMuxed: senderMuxed, retryError: StreamMuxRetry(sender: true, receiver: false))
        }

        // Let caller decide whether to start receiver (returns nil on sender error or working-tree blob reuse).
        guard let receiverReq = try makeReceiverRequest(senderHeader) else {
            try? sWriter.close()
            try waitForExit(sender, within: .seconds(10), check: check)
            if sender.terminationReason != .exit || sender.terminationStatus != 0 {
                try mapExitError(sender, isMuxed: senderMuxed, retryError: StreamMuxRetry(sender: true, receiver: false))
            }
            return StreamResult(senderHeader: senderHeader, senderTrailer: nil, receiverResponse: nil, packBytes: 0)
        }

        // Phase 2: Spawn receiver and pump D/E/H frames with O(1) memory and backpressure.
        let receiver = makeProcess(receiverCmd)
        let rIn = Pipe(), rOut = Pipe()
        receiver.standardInput = rIn
        receiver.standardOutput = rOut
        receiver.standardError = FileHandle.nullDevice
        let rWriter = rIn.fileHandleForWriting, rReader = rOut.fileHandleForReading
        defer { try? rWriter.close(); try? rReader.close() }
        guard fcntl(rWriter.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
              fcntl(rWriter.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(rReader.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw interrupted }
        do { try receiver.run() } catch { throw noPython }
        defer { terminateLater(receiver) }

        var toReceiver = [scriptHeader, encodeFrame(kind: 0x4d, payload: receiverReq)]
        var rWriteOffset = 0
        var receiverDecoder = FrameDecoder()
        var receiverResponse: Data?
        var senderTrailer: Data?
        var sawPackEOF = false
        var abortedBySenderError = false
        var packBytes: Int64 = 0
        var receiverInClosed = false
        var receiverOutEOF = false

        func drainSenderFrames() throws {
            while let frame = try senderDecoder.nextFrame() {
                lastActivity = .now
                switch frame.kind {
                case 0x48: // 'H'
                    break
                case 0x44: // 'D'
                    guard !sawPackEOF else { throw interrupted }
                    packBytes += Int64(frame.payload.count)
                    toReceiver.append(encodeFrame(kind: 0x44, payload: frame.payload))
                case 0x45: // 'E'
                    guard !sawPackEOF else { throw interrupted }
                    sawPackEOF = true
                    toReceiver.append(encodeFrame(kind: 0x45))
                case 0x4d: // 'M'
                    senderTrailer = frame.payload
                    if !sawPackEOF {
                        // Sender errored mid-stream before pack EOF: stop receiver without sending 'E'.
                        abortedBySenderError = true
                        toReceiver.removeAll()
                        if !receiverInClosed {
                            receiverInClosed = true
                            try? rWriter.close()
                        }
                        terminateLater(receiver)
                    }
                default:
                    throw interrupted
                }
            }
        }

        // Drain any frames already buffered in senderDecoder right after senderHeader.
        try drainSenderFrames()

        while !abortedBySenderError && (sender.isRunning || !senderEOF || receiver.isRunning || !receiverOutEOF) {
            try check()
            guard ContinuousClock.now - lastActivity < idleTimeout else { throw timedOut }
            // Stop pumping immediately if receiver already emitted a response or exited before pack EOF.
            if receiverOutEOF && !sawPackEOF && (receiverResponse != nil || !receiver.isRunning) {
                break
            }

            // Backpressure: pause reading senderOut when outbound queue exceeds 512 KiB.
            let queuedBytes = toReceiver.reduce(0) { $0 + $1.count } - rWriteOffset
            let wantSenderRead = !senderEOF && (sawPackEOF || queuedBytes < 512 * 1024)
            let wantReceiverWrite = !receiverInClosed && !toReceiver.isEmpty
            let wantReceiverRead = !receiverOutEOF

            var fds = [
                pollfd(fd: wantSenderRead ? sReader.fileDescriptor : -1, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wantReceiverWrite ? rWriter.fileDescriptor : -1, events: Int16(POLLOUT), revents: 0),
                pollfd(fd: wantReceiverRead ? rReader.fileDescriptor : -1, events: Int16(POLLIN), revents: 0),
            ]
            if poll(&fds, 3, 50) < 0 {
                if errno == EINTR { continue }
                throw interrupted
            }

            if fds[0].revents != 0 {
                let n = read(sReader.fileDescriptor, &scratch, scratch.count)
                if n == 0 {
                    senderEOF = true
                    if !sawPackEOF && !receiverInClosed {
                        // Sender closed without 'E': close receiver stdin so it aborts cleanly.
                        toReceiver.removeAll()
                        receiverInClosed = true
                        try? rWriter.close()
                    }
                } else if n > 0 {
                    lastActivity = .now
                    scratch.withUnsafeBufferPointer { buf in
                        senderDecoder.append(UnsafeBufferPointer(start: buf.baseAddress, count: n))
                    }
                    try drainSenderFrames()
                } else if errno != EINTR && errno != EAGAIN {
                    throw interrupted
                }
            }

            if fds[1].revents != 0, !toReceiver.isEmpty {
                let part = toReceiver[0]
                let n = part.withUnsafeBytes { raw in
                    write(rWriter.fileDescriptor, raw.baseAddress?.advanced(by: rWriteOffset), raw.count - rWriteOffset)
                }
                if n > 0 {
                    rWriteOffset += n
                    lastActivity = .now
                    if rWriteOffset == part.count {
                        toReceiver.removeFirst()
                        rWriteOffset = 0
                    }
                } else if n < 0 && errno != EINTR && errno != EAGAIN {
                    // Receiver closed stdin early (e.g. rejected check_target); keep draining receiverOut for its error M frame.
                    toReceiver.removeAll()
                    rWriteOffset = 0
                    receiverInClosed = true
                    try? rWriter.close()
                }
                if toReceiver.isEmpty && sawPackEOF && !receiverInClosed {
                    receiverInClosed = true
                    try? rWriter.close()
                }
            }

            if fds[2].revents != 0 {
                let n = read(rReader.fileDescriptor, &scratch, scratch.count)
                if n == 0 {
                    receiverOutEOF = true
                } else if n > 0 {
                    lastActivity = .now
                    scratch.withUnsafeBufferPointer { buf in
                        receiverDecoder.append(UnsafeBufferPointer(start: buf.baseAddress, count: n))
                    }
                    while let frame = try receiverDecoder.nextFrame() {
                        if frame.kind == 0x4d { receiverResponse = frame.payload }
                        else if frame.kind != 0x48 { throw interrupted }
                    }
                } else if errno != EINTR && errno != EAGAIN {
                    throw interrupted
                }
            }
        }

        try check()
        if abortedBySenderError {
            try waitForExit(sender, within: .seconds(10), check: check)
            return StreamResult(senderHeader: senderHeader, senderTrailer: senderTrailer, receiverResponse: nil, packBytes: packBytes)
        }
        if receiverOutEOF && !sawPackEOF && (receiverResponse != nil || !receiver.isRunning) {
            // Receiver returned an early error or died before sender finished streaming.
            terminateLater(sender)
            try waitForExit(receiver, within: .seconds(10), check: check)
            if let receiverResponse {
                return StreamResult(senderHeader: senderHeader, senderTrailer: nil, receiverResponse: receiverResponse, packBytes: packBytes)
            }
            try mapExitError(receiver, isMuxed: receiverMuxed && packBytes == 0,
                             retryError: StreamMuxRetry(sender: false, receiver: true))
        }
        try waitForExit(sender, within: .seconds(10), check: check)
        try waitForExit(receiver, within: .seconds(10), check: check)

        if sender.terminationReason != .exit || sender.terminationStatus != 0 {
            try mapExitError(sender, isMuxed: senderMuxed && packBytes == 0,
                             retryError: StreamMuxRetry(sender: true, receiver: false))
        }
        if receiver.terminationReason != .exit || receiver.terminationStatus != 0 {
            try mapExitError(receiver, isMuxed: receiverMuxed && packBytes == 0,
                             retryError: StreamMuxRetry(sender: false, receiver: true))
        }
        guard sawPackEOF, !senderDecoder.hasTrailingBytes, !receiverDecoder.hasTrailingBytes else {
            throw interrupted
        }
        return StreamResult(senderHeader: senderHeader, senderTrailer: senderTrailer,
                            receiverResponse: receiverResponse, packBytes: packBytes)
    }
}

// MARK: - SyncBar-owned SSH ControlMaster pool

/// Keeps one SyncBar-owned SSH ControlMaster per remote endpoint while active, avoiding ~450ms SSH handshakes
/// on every poll or handoff step. Uses `ControlPersist=no` with an EOF-bound remote sentinel so a crash or kill
/// immediately closes the master and leaves zero lingering background SSH processes.
private actor SSHMuxPool {
    static let shared = SSHMuxPool()

    struct Lease: Sendable {
        fileprivate let endpoint: GitHandoffTransport.Endpoint
        fileprivate let id: UUID
        let socket: String
    }

    private final class Master: @unchecked Sendable {
        let id = UUID()
        let folder: URL
        let socket: String
        let process: Process
        let keepAlive: FileHandle
        var active = 0
        var idleTask: Task<Void, Never>?
        private var isClosed = false

        init(folder: URL, socket: String, process: Process, keepAlive: FileHandle) {
            self.folder = folder
            self.socket = socket
            self.process = process
            self.keepAlive = keepAlive
        }

        var isAlive: Bool {
            !isClosed && process.isRunning && FileManager.default.fileExists(atPath: socket)
        }

        func shutdown() {
            guard !isClosed else { return }
            isClosed = true
            idleTask?.cancel()
            idleTask = nil
            try? keepAlive.close()
            if process.isRunning {
                process.terminate()
                let proc = process
                let dir = folder
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                    if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
                    try? FileManager.default.removeItem(at: dir)
                }
            } else {
                try? FileManager.default.removeItem(at: folder)
            }
        }
    }

    private var masters: [GitHandoffTransport.Endpoint: Master] = [:]
    private var connecting: [GitHandoffTransport.Endpoint: Task<Master?, Never>] = [:]
    private var generation = 0
    private let idleSeconds: Duration = .seconds(90)

    func acquire(_ target: SSHTarget) async -> Lease? {
        guard let endpoint = try? GitHandoffTransport.parseEndpoint(target) else { return nil }
        if let existing = masters[endpoint] {
            if existing.isAlive {
                existing.idleTask?.cancel()
                existing.idleTask = nil
                existing.active += 1
                return Lease(endpoint: endpoint, id: existing.id, socket: existing.socket)
            }
            existing.shutdown()
            masters[endpoint] = nil
        }

        let gen = generation
        let task: Task<Master?, Never>
        if let inflight = connecting[endpoint] {
            task = inflight
        } else {
            task = Task.detached(priority: .utility) {
                Self.connectMaster(endpoint)
            }
            connecting[endpoint] = task
        }

        let master = await task.value
        if connecting[endpoint] == task { connecting[endpoint] = nil }
        guard gen == generation, let master, master.isAlive else {
            master?.shutdown()
            return nil
        }
        if let existing = masters[endpoint], existing.id != master.id {
            master.shutdown()
            if existing.isAlive {
                existing.idleTask?.cancel()
                existing.idleTask = nil
                existing.active += 1
                return Lease(endpoint: endpoint, id: existing.id, socket: existing.socket)
            }
            return nil
        }
        master.idleTask?.cancel()
        master.idleTask = nil
        masters[endpoint] = master
        master.active += 1
        return Lease(endpoint: endpoint, id: master.id, socket: master.socket)
    }

    func release(_ lease: Lease, failed: Bool) {
        guard let master = masters[lease.endpoint], master.id == lease.id else { return }
        master.active = max(0, master.active - 1)
        if failed || !master.isAlive {
            masters[lease.endpoint] = nil
            master.shutdown()
            return
        }
        if master.active == 0 {
            let endpoint = lease.endpoint
            let id = master.id
            let delay = idleSeconds
            master.idleTask?.cancel()
            master.idleTask = Task {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self.evictIfIdle(endpoint: endpoint, id: id)
            }
        }
    }

    private func evictIfIdle(endpoint: GitHandoffTransport.Endpoint, id: UUID) {
        guard let master = masters[endpoint], master.id == id, master.active == 0 else { return }
        masters[endpoint] = nil
        master.shutdown()
    }

    func closeAll() {
        generation += 1
        for task in connecting.values { task.cancel() }
        connecting.removeAll()
        for master in masters.values { master.shutdown() }
        masters.removeAll()
    }

    private static func connectMaster(_ endpoint: GitHandoffTransport.Endpoint) -> Master? {
        var template = Array("/tmp/syncbar-git.XXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { return nil }
        let dirPath = String(decoding: template.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self)
        let folder = URL(filePath: dirPath, directoryHint: .isDirectory)
        let socket = folder.appending(path: "s").path(percentEncoded: false)

        let options = GitHandoffTransport.sshOptions(controlPath: socket, master: true)
        let port = endpoint.port.map { ["-p", String($0)] } ?? []
        let args = ["-T"] + options.flatMap { ["-o", $0] } + port + ["--", endpoint.destination, GitHandoffTransport.sentinel]
        let process = GitHandoffTransport.makeProcess(("/usr/bin/ssh", args))
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let keepAlive = stdin.fileHandleForWriting
        let reader = stdout.fileHandleForReading
        guard fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else {
            try? keepAlive.close(); try? reader.close()
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
        do { try process.run() } catch {
            try? keepAlive.close(); try? reader.close()
            try? FileManager.default.removeItem(at: folder)
            return nil
        }

        // Wait up to 15 seconds for "OK\n" proving the ControlMaster is authenticated and listening.
        var pfd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var ready = Data()
        var buf = [UInt8](repeating: 0, count: 64)
        let deadline = ContinuousClock.now + .seconds(15)
        var ok = false
        while process.isRunning && .now < deadline {
            if Task.isCancelled { break }
            let rc = poll(&pfd, 1, 50)
            if rc > 0 && pfd.revents != 0 {
                let n = read(reader.fileDescriptor, &buf, buf.count)
                if n > 0 {
                    ready.append(contentsOf: buf.prefix(n))
                    if ready.contains(0x0a) {
                        ok = String(decoding: ready, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "OK"
                        break
                    }
                } else if n == 0 {
                    break
                }
            }
        }
        try? reader.close()
        guard ok && process.isRunning && FileManager.default.fileExists(atPath: socket) else {
            try? keepAlive.close()
            if process.isRunning { process.terminate() }
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
        return Master(folder: folder, socket: socket, process: process, keepAlive: keepAlive)
    }
}
