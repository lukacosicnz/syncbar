import Foundation

/// Turns Syncthing's ever-growing byte counters into speeds.
struct RateMeter: Sendable {
    /// Seconds after which a new speed has mostly replaced the old one.
    private static let smoothing = 4.0
    private static let historyLength: TimeInterval = 120
    /// Seconds for which a speed may outlast the last bytes once everything has arrived.
    private static let aftermath: TimeInterval = 3
    /// Bytes per second that are only messages to keep a connection alive.
    private static let chatter = 500.0

    var download: Double { Self.audible(exact.download) }
    var upload: Double { Self.audible(exact.upload) }
    /// Empty while nothing moves. Then nobody has to look at the same zeros again and again.
    private(set) var history: [RateSample] = []
    private var exact = (download: 0.0, upload: 0.0)
    /// Bytes counted since the previous sample, for the traffic log.
    private(set) var lastDelta: (download: Int64, upload: Int64) = (0, 0)
    private var previous: (time: Date, received: Int64, sent: Int64)?

    /// - Parameter isWorking: Whether something is left to transfer. During a transfer the average bridges the gaps
    ///   between two blocks. After it, it would fall for half a minute, next to a headline that says "Up to date".
    mutating func add(received: Int64, sent: Int64, at time: Date, isWorking: Bool = true) {
        lastDelta = (0, 0)
        let elapsed = previous.map { time.timeIntervalSince($0.time) }
        // Two at practically the same time say nothing about the speed. The next one counts from the first.
        if let elapsed, (0...0.05).contains(elapsed) { return }
        defer { previous = (time, received, sent) }
        guard let previous, let elapsed, elapsed > 0 else { return }

        // Counters restart at zero with the daemon, and shrink when one of several connections closes.
        lastDelta = (max(0, received - previous.received), max(0, sent - previous.sent))
        if elapsed > 30 {
            // The Mac slept or the daemon was away. An average over that gap says nothing about now.
            exact = (0, 0)
        } else {
            let weight = 1 - exp(-elapsed / Self.smoothing)
            exact.download += weight * (Double(lastDelta.download) / elapsed - exact.download)
            exact.upload += weight * (Double(lastDelta.upload) / elapsed - exact.upload)
        }
        let sample = RateSample(time: time, download: Self.audible(Double(lastDelta.download) / elapsed), upload: Self.audible(Double(lastDelta.upload) / elapsed))
        if history.isEmpty { history = [RateSample(time: previous.time, download: 0, upload: 0)] }
        history.append(sample)
        // Also those that seem to lie ahead, after the clock has been set back.
        history.removeAll { !(0...Self.historyLength).contains(time.timeIntervalSince($0.time)) }
        if history.allSatisfy({ $0.download == 0 && $0.upload == 0 }) { history = [] }
        if !isWorking {
            let recent = history.filter { time.timeIntervalSince($0.time) < Self.aftermath }
            exact.download = min(exact.download, recent.map(\.download).max() ?? 0)
            exact.upload = min(exact.upload, recent.map(\.upload).max() ?? 0)
        }
    }

    private static func audible(_ rate: Double) -> Double { rate < chatter ? 0 : rate }

    /// Call when the daemon goes away, so stale speeds don't linger.
    mutating func reset() { self = RateMeter() }
}

/// Fills in upload progress that Syncthing doesn't report.
///
/// What a peer still needs is only known when it says so: every few seconds, or not until a file is complete.
/// In between, the bytes sent to it are subtracted. Its word always comes a little late, though, and taking it
/// literally would make the number jump back up each time. So it's approached gradually instead.
struct UploadEstimator: Sendable {
    /// Seconds in which most of a difference to the peer's word is made up.
    private static let correction = 15.0
    /// How long the number stands still before it goes up again.
    private static let patience: TimeInterval = 8
    /// Below that, the messages around the data are as big as the data.
    private static let tooSmall: Int64 = 1_000_000

    private struct Estimate: Sendable {
        /// The peer's word, and how much was sent since.
        var need: Int64
        var credited: Int64 = 0
        /// Counter value seen last.
        var sent: Int64
        var remaining: Double
        var time: Date
        var lastProgress: Date
    }
    private var estimates: [String: Estimate] = [:]

    /// - Parameters:
    ///   - need: what the peer still needs, as reported.
    ///   - sent: the running total of bytes sent to it.
    mutating func remaining(for peer: String, need: Int64, sent: Int64, at time: Date) -> Int64 {
        guard need > Self.tooSmall else {
            estimates[peer] = nil
            return max(0, need)
        }
        guard var estimate = estimates[peer] else {
            estimates[peer] = Estimate(need: need, sent: sent, remaining: Double(need), time: time, lastProgress: time)
            return need
        }
        // The counter starts over with every connection.
        let delta = max(0, sent - estimate.sent)
        estimate.sent = sent
        if need == estimate.need {
            estimate.credited += delta
        } else {
            // Files that were added count at once.
            estimate.remaining += Double(max(0, need - estimate.need))
            estimate.need = need
            estimate.credited = 0
        }

        let reported = Double(need - estimate.credited)
        let expected = estimate.remaining - Double(delta)
        let weight = 1 - exp(-max(0, time.timeIntervalSince(estimate.time)) / Self.correction)
        // Protocol overhead and re-sent blocks mean "sent" can overshoot. Only the peer can say it's done.
        let next = max(Double(need) / 50, 1, reported > expected ? expected + weight * (reported - expected) : reported)
        if next < estimate.remaining { estimate.lastProgress = time }
        if next < estimate.remaining || time.timeIntervalSince(estimate.lastProgress) > Self.patience { estimate.remaining = next }
        estimate.time = time
        estimates[peer] = estimate
        return Int64(estimate.remaining)
    }

    /// More was sent than the peer needed, so it must be getting something for a second time. How much is anyone's guess.
    var isGuessing: Bool { estimates.values.contains { $0.credited > $0.need + $0.need / 50 } }

    /// Call when servers may have been removed. Nobody would ever correct the guess about one that is gone.
    mutating func forget(except peers: Set<String>) { estimates = estimates.filter { peers.contains($0.key) } }
    mutating func reset() { estimates = [:] }
}

/// Follows one batch of work from the first missing byte to the last.
///
/// Syncthing expresses progress relative to the whole folder, where a 1 GB upload into a 500 GB folder
/// starts at 99.8 %. People want to know how far along *this* is.
struct JobTracker: Sendable {
    struct Report: Sendable, Equatable {
        var isActive = false
        /// `nil` when there's too little to do for a percentage.
        var progress: Double?
        var timeRemaining: TimeInterval?
        var isWaiting = false
        var isStalled = false
    }

    /// Work that goes its own way: what comes in, and what goes out to each server. They run side by side, so the
    /// slowest one decides when everything is done.
    struct Lane: Sendable, Equatable {
        var bytes: Int64
        /// Bytes per second on the network.
        var rate: Double
    }

    private static let waitAfter: TimeInterval = 10, stallAfter: TimeInterval = 180
    /// A percentage of less than that says nothing.
    private static let smallestTotal = Amount(items: 10, bytes: 1_000_000)
    /// Work often arrives in bursts. A short lull doesn't end the batch.
    private static let lingerAfter: TimeInterval = 3

    private var total: Int64 = 0
    private var remaining: Int64 = 0
    private var totalItems = 0
    private var startedAt: Date?
    private var lastProgressAt: Date?
    private var finishedAt: Date?
    private var lastUpdate: Date?
    private var lanes: [String: Lane] = [:]
    /// Bytes per second by which each lane shrinks. Includes data copied locally, which never shows up as
    /// network traffic.
    private var paces: [String: Double] = [:]

    /// - Parameter isInterrupted: whether nothing is left to do only because a server that took part is gone. It goes
    ///   on where it stopped when the server is back.
    mutating func update(_ new: [String: Lane], items: Int, networkRate: Double, isConnected: Bool, isInterrupted: Bool = false, now: Date) -> Report {
        let bytes = new.values.reduce(0) { $0 + $1.bytes }
        guard bytes > 0 || items > 0 else {
            if isInterrupted {
                (lastUpdate, lastProgressAt) = (now, now)
                return Report()
            }
            if startedAt != nil, finishedAt == nil { finishedAt = now }
            if let finishedAt, now.timeIntervalSince(finishedAt) > Self.lingerAfter { self = JobTracker() }
            remaining = 0
            lanes = [:]
            lastUpdate = now
            return Report()
        }
        finishedAt = nil
        defer { lanes = new }

        guard let startedAt, let lastUpdate else {
            self.startedAt = now
            lastProgressAt = now
            self.lastUpdate = now
            total = bytes
            remaining = bytes
            totalItems = items
            return Report(isActive: true, progress: hasScale ? 0 : nil)
        }

        let elapsed = now.timeIntervalSince(lastUpdate)
        if elapsed > 30 || elapsed < 0 { // Slept in between, or the clock has been set back.
            paces = [:]
            lastProgressAt = now
            self.startedAt = min(startedAt, now)
        }
        let moved = remaining - bytes
        if moved < 0 { total += -moved } // More work arrived.
        if moved > 0 || networkRate > 1000 { lastProgressAt = now }
        if elapsed > 0.05, elapsed <= 30 {
            let weight = 1 - exp(-elapsed / 12)
            paces = Dictionary(uniqueKeysWithValues: new.map { name, lane in
                let pace = paces[name] ?? 0, moved = (lanes[name]?.bytes ?? lane.bytes) - lane.bytes
                return (name, pace + weight * (Double(max(0, moved)) / elapsed - pace))
            })
        }
        remaining = bytes
        totalItems = max(totalItems, items)
        self.lastUpdate = now

        var report = Report(isActive: true)
        report.progress = if total >= Self.smallestTotal.bytes {
            min(1, max(0, 1 - Double(bytes) / Double(total)))
        } else if hasScale {
            1 - Double(items) / Double(totalItems)
        } else {
            nil
        }
        report.isWaiting = isConnected && now.timeIntervalSince(lastProgressAt ?? now) > Self.waitAfter
        report.isStalled = isConnected && now.timeIntervalSince(lastProgressAt ?? now) > Self.stallAfter
        // The first seconds say little about the rest. Before any files arrive, the two sides also tell each other what
        // they have, and that's no measure at all.
        let age = now.timeIntervalSince(startedAt)
        let hasBegun = total - bytes > min(total / 100, 2_000_000)
        if bytes > 0, hasBegun && age >= 3 || age >= 30, !report.isStalled { report.timeRemaining = longest(new, of: bytes) }
        return report
    }

    /// How long the slowest lane takes, or `nil` if one of them hasn't got going yet.
    private func longest(_ lanes: [String: Lane], of bytes: Int64) -> TimeInterval? {
        var longest = 0.0
        for (name, lane) in lanes where lane.bytes > bytes / 100 {
            let speed = max(paces[name] ?? 0, lane.rate)
            guard speed > 1000 else { return nil }
            longest = max(longest, Double(lane.bytes) / speed)
        }
        return longest
    }

    private var hasScale: Bool { total >= Self.smallestTotal.bytes || totalItems >= Self.smallestTotal.items }

    mutating func reset() { self = JobTracker() }
}
