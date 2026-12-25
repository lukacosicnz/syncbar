import Foundation

/// How busy a server is.
public struct ServerHealth: Sendable, Equatable {
    /// 0…1, averaged over all cores and the last seconds. `nil` in the first reading: this can only be said
    /// after a second look, a moment later.
    public var processor: Double?
    /// Bytes. What the system can give up at any moment, such as cached files, doesn't count as used.
    public var memoryUsed: Int64
    public var memoryTotal: Int64
    /// `nil` for a server without one.
    public var battery: Battery?

    public struct Battery: Sendable, Equatable {
        public enum Power: Sendable, Equatable {
            /// Plugged in, but not charging: it's full, or stops at a limit that protects the battery.
            case pluggedIn
            case charging, discharging
        }
        /// 0…1
        public var level: Double
        public var power: Power

        public init(level: Double, power: Power) {
            self.level = level
            self.power = power
        }
    }

    public init(processor: Double?, memoryUsed: Int64, memoryTotal: Int64, battery: Battery? = nil) {
        self.processor = processor
        self.memoryUsed = memoryUsed
        self.memoryTotal = memoryTotal
        self.battery = battery
    }
}

/// Watches how busy a server is, over one ssh connection for as long as somebody wants to know. Nothing is
/// changed or left behind on the server.
public struct HealthProbe: Sendable {
    /// Tests put a stand-in here.
    var ssh = SSHClient(connectTimeout: 8)

    public init() {}

    /// A new reading every few seconds, the first one as soon as the server answers. Never asks for a password: if ssh
    /// would have to, this fails.
    public func readings(of target: SSHTarget) -> AsyncThrowingStream<ServerHealth, any Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                do {
                    try await watch(target) { continuation.yield($0) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func watch(_ target: SSHTarget, _ report: (ServerHealth) -> Void) async throws(ServerSetupError) {
        let target = try target.resolved(), mark = RemoteMessage.randomMark()
        let process = try ssh.connect(to: target)
        let sender = Task { await process.send(Data(RemoteScript(action: .watchHealth, mark: mark).text.utf8)) }
        defer {
            sender.cancel()
            process.terminate()
        }
        var readings = HealthReadings(), messages: [String] = [], lastLine: String?, failure: ServerSetupError?
        await withTaskCancellationHandler {
            for await output in process.output {
                switch output {
                case .diagnostic(let line): messages.append(line)
                case .line(let line):
                    switch RemoteMessage.parse(line, mark: mark).message {
                    case .fact(let name, let value): if let health = readings.add(name, value) { report(health) }
                    case .failed(_, let message): failure = .failed(step: .connect, message: message)
                    case nil: lastLine = RemoteMessage.printable(line) ?? lastLine
                    default: break
                    }
                }
            }
        } onCancel: {
            process.terminate()
        }
        if Task.isCancelled { throw .cancelled }
        if let failure { throw failure }
        await process.ended()
        guard !readings.hasStarted else { throw .failed(step: .connect, message: "The connection to the server was lost.") }
        throw SSHFailure.error(status: process.exitStatus, messages: messages, answer: lastLine, target: target)
    }
}

/// Makes sense of what `RemoteScript.health` reports.
struct HealthReadings {
    /// Time the processor has spent since the server started, in whatever unit.
    private struct Effort { var busy: Double, total: Double }

    private(set) var hasStarted = false
    private var batteries: [ServerHealth.Battery] = []
    private var memory: (used: Int64, total: Int64)?
    /// Oldest first. Averaging over a few of them keeps the number from jumping around.
    private var efforts: [Effort] = []
    private static let window = 4

    /// Returns a reading whenever one is complete.
    mutating func add(_ fact: String, _ value: String) -> ServerHealth? {
        hasStarted = true
        switch fact {
        case "battery":
            Self.battery(value).map { batteries.append($0) }
            return nil
        case "memory":
            memory = Self.memory(value)
            return nil
        case "processor":
            // user, nice, system, idle, iowait, irq, softirq, steal. What follows is part of the first two.
            let times = value.split(separator: " ").prefix(8).compactMap { Int64($0).map(Double.init) }
            guard times.count >= 4 else { return nil }
            let total = times.reduce(0, +)
            efforts.append(Effort(busy: total - times[3] - (times.count > 4 ? times[4] : 0), total: total))
        case "idle":
            guard let idle = Double(value), (0...100).contains(idle) else { return nil }
            // This already covers a second of its own.
            if efforts.isEmpty { efforts = [Effort(busy: 0, total: 0)] }
            let last = efforts[efforts.count - 1]
            efforts.append(Effort(busy: last.busy + 100 - idle, total: last.total + 100))
        default: return nil
        }
        efforts = efforts.suffix(Self.window)
        defer { batteries = [] }
        guard let memory else { return nil }
        return ServerHealth(processor: processor, memoryUsed: memory.used, memoryTotal: memory.total, battery: combined)
    }

    private var processor: Double? {
        guard let first = efforts.first, let last = efforts.last, last.total > first.total else { return nil }
        return min(1, max(0, (last.busy - first.busy) / (last.total - first.total)))
    }

    /// Some laptops have two. They count as one that is half full if one of them is empty.
    private var combined: ServerHealth.Battery? {
        guard !batteries.isEmpty else { return nil }
        let powers = batteries.map(\.power)
        return .init(level: batteries.reduce(0) { $0 + $1.level } / Double(batteries.count),
                     power: powers.contains(.charging) ? .charging : powers.contains(.discharging) ? .discharging : .pluggedIn)
    }

    /// "72 Not charging" from Linux, "72 AC attached" from macOS.
    private static func battery(_ text: String) -> ServerHealth.Battery? {
        let parts = text.split(separator: " ", maxSplits: 1)
        guard let level = parts.first.flatMap({ Double($0) }), (0...100).contains(level) else { return nil }
        let power: ServerHealth.Battery.Power = switch parts.dropFirst().first?.lowercased() {
        case "charging", "finishing charge": .charging
        case "discharging": .discharging
        default: .pluggedIn
        }
        return .init(level: level / 100, power: power)
    }

    /// "MemTotal: 31491868 kB MemAvailable: 29397580 kB"
    private static func memory(_ text: String) -> (used: Int64, total: Int64)? {
        let words = text.split(separator: " ")
        // The server may say anything. Numbers beyond a petabyte aren't worth calculating with.
        let values = Dictionary(zip(words, words.dropFirst()).compactMap { name, value in
            Int64(value).flatMap { name.hasSuffix(":") && (0...1 << 40).contains($0) ? (String(name.dropLast()), $0) : nil }
        }) { first, _ in first }
        guard let total = values["MemTotal"], total > 0 else { return nil }
        // Kernels before 3.14 don't say what is available. This comes close.
        let available = values["MemAvailable"] ?? ["MemFree", "Buffers", "Cached"].reduce(0) { $0 + (values[$1] ?? 0) }
        let used = values["MemUsed"] ?? total - available
        // In a container or a virtual machine, the modules may be those of the whole computer.
        let installed = values["MemInstalled"].flatMap { total <= $0 && total >= $0 / 4 * 3 ? $0 : nil }
        return (min(max(0, used), total) * 1024, (installed ?? total) * 1024)
    }
}
