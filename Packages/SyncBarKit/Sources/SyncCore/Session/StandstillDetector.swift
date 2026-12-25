import Foundation
import SyncthingKit

/// What a server has to get from this Mac in one folder.
struct Delivery: Hashable, Sendable {
    var folder: String
    var server: DeviceID
}

struct Amount: Sendable, Equatable {
    /// Including deletions.
    var items = 0
    var deletions = 0
    var bytes: Int64 = 0

    static func - (a: Amount, b: Amount) -> Amount {
        let items = max(0, a.items - b.items)
        // The two can be from different moments. There are never more deletions than items.
        return Amount(items: items, deletions: min(items, max(0, a.deletions - b.deletions)), bytes: max(0, a.bytes - b.bytes))
    }
}

/// Notices when a server is connected but has stopped taking what it needs.
///
/// Syncthing doesn't pass on that another device has given up on a file. The file just stays on the list, which looks
/// like a transfer that never ends.
struct StandstillDetector: Sendable {
    /// A few small files go through at once or not at all. Before it takes a lot of them, a server may be busy with
    /// its own files for a while.
    var shortPatience: TimeInterval = 60, patience: TimeInterval = 180
    private static let few = Amount(items: 50, bytes: 20_000_000)
    /// Bytes per second that mean nothing. An idle connection carries a message now and then.
    private static let chatter = 500.0
    /// More than that is a delivery.
    private static let substantial = 20_000.0

    private struct Watch: Sendable {
        /// What was needed at which time, oldest first.
        var samples: [(time: Date, amount: Amount)] = []
        /// Bytes sent lately that can only have been for this.
        var sent = 0.0
        var stuck = Amount()

        mutating func add(_ amount: Amount, at now: Date, keeping duration: TimeInterval) {
            guard samples.last?.amount != amount || now.timeIntervalSince(samples.last?.time ?? .distantPast) >= 5 else { return }
            samples.append((now, amount))
            // One that is older than needed stays, to say what was the case since then.
            while samples.count > 1, now.timeIntervalSince(samples[1].time) >= duration { samples.removeFirst() }
        }

        /// What has been needed all along.
        func constant(for duration: TimeInterval, until now: Date) -> Amount? {
            guard let first = samples.lastIndex(where: { now.timeIntervalSince($0.time) >= duration }) else { return nil }
            let amounts = samples[first...].map(\.amount)
            return Amount(items: amounts.map(\.items).min() ?? 0, deletions: amounts.map(\.deletions).min() ?? 0, bytes: amounts.map(\.bytes).min() ?? 0)
        }
    }

    private var watches: [Delivery: Watch] = [:]
    private var counters: [DeviceID: Int64] = [:]
    /// Servers that were getting something else a moment ago.
    private var busy: Set<DeviceID> = []
    private var updatedAt: Date?

    /// - Parameters:
    ///   - needs: what servers that are connected and accept the folder still need.
    ///   - sent: the running total of bytes sent to each.
    /// - Returns: the part of it that isn't moving.
    mutating func update(_ needs: [Delivery: Amount], sent: [DeviceID: Int64], at now: Date) -> [Delivery: Amount] {
        let elapsed = updatedAt.map { now.timeIntervalSince($0) } ?? 0
        // While the Mac was asleep, no server had a chance to take anything. And the clock may have been set back.
        if elapsed > 30 || elapsed < 0 { watches = [:] }
        watches = watches.filter { (needs[$0.key]?.items ?? 0) > 0 }

        let active = Set(needs.filter { delivery, amount in amount.items > (watches[delivery]?.stuck.items ?? 0) }.keys.map(\.server))
        for (delivery, amount) in needs where amount.items > 0 {
            var watch = watches[delivery] ?? Watch()
            let before = counters[delivery.server], total = sent[delivery.server] ?? 0
            let moved = Double(max(0, total - (before ?? total)))
            // One stuck file doesn't come loose because another one is on its way.
            let isForSomethingElse = watch.stuck.items > 0 && (active.contains(delivery.server) || busy.contains(delivery.server))
            watch.sent = isForSomethingElse ? 0 : max(0, watch.sent - elapsed * Self.chatter) + moved
            // A server that puts together a big file from what it already has gets on without any traffic.
            let isShrinking = !isForSomethingElse && watch.samples.last.map { $0.amount.items == amount.items && amount.bytes < $0.amount.bytes } ?? false
            if watch.sent > Self.substantial || isShrinking { watch = Watch() }

            watch.add(amount, at: now, keeping: patience)
            if let constant = watch.constant(for: shortPatience, until: now), constant.items <= Self.few.items, constant.bytes <= Self.few.bytes {
                watch.stuck = constant
            } else {
                watch.stuck = watch.constant(for: patience, until: now) ?? Amount()
            }
            watches[delivery] = watch
        }
        busy = active
        counters = sent
        updatedAt = now
        return watches.compactMapValues { $0.stuck.items > 0 ? $0.stuck : nil }
    }

    /// Gives a server another chance.
    mutating func forget(_ delivery: Delivery) { watches[delivery] = nil }
    mutating func reset() { watches = [:] }
}
