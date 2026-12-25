import Foundation

/// Bytes transferred per day.
///
/// The daemon only knows totals since it started, and it keeps running while the app is closed. The last
/// totals are therefore saved along with the run they belong to: on the next launch the difference is
/// what was transferred in between.
struct TrafficLedger: Sendable, Equatable, Codable {
    private(set) var days: [TrafficDay] = []
    private var run = ""
    private var received: Int64 = 0
    private var sent: Int64 = 0

    static let limit = 400
    private static let anotherRun = "another"

    /// - Parameter startedAt: when the run began.
    mutating func record(run: String, startedAt: Date? = nil, received: Int64, sent: Int64, at date: Date, calendar: Calendar = .current) {
        // A new run starts counting from zero, so its totals are all new traffic.
        let isSameRun = run == self.run, isFirstContact = self.run.isEmpty, isAnother = self.run == Self.anotherRun
        let download = isSameRun ? received - self.received : received
        let upload = isSameRun ? sent - self.sent : sent
        (self.run, self.received, self.sent) = (run, received, sent)
        if isAnother { return }
        guard download > 0 || upload > 0 else { return }
        // What a Syncthing that has been running for weeks did before this app came along wasn't done today.
        if isFirstContact, let startedAt, !calendar.isDate(startedAt, inSameDayAs: date) { return }

        // Flying west can bring back a day that was over already.
        let day = Self.key(for: date, calendar: calendar), next = (days.lastIndex { $0.day <= day } ?? -1) + 1
        if next == 0 || days[next - 1].day != day { days.insert(TrafficDay(day: day, download: 0, upload: 0), at: next) }
        let index = days.lastIndex { $0.day == day } ?? next
        days[index].download += max(0, download)
        days[index].upload += max(0, upload)
        if days.count > Self.limit { days.removeFirst(days.count - Self.limit) }
    }

    /// Call before following another Syncthing. What that one has done so far is old news, or has been counted already.
    mutating func expectAnotherRun() { run = Self.anotherRun }

    func today(_ date: Date, calendar: Calendar = .current) -> TrafficDay {
        let key = Self.key(for: date, calendar: calendar)
        return days.last { $0.day == key } ?? TrafficDay(day: key, download: 0, upload: 0)
    }

    /// The last `count` days, oldest first, with quiet days filled in.
    func history(days count: Int, until date: Date, calendar: Calendar = .current) -> [TrafficDay] {
        let known = Dictionary(days.map { ($0.day, $0) }) { $1 }
        return (0..<count).reversed().compactMap { ago in
            calendar.date(byAdding: .day, value: -ago, to: date).map { day in
                let key = Self.key(for: day, calendar: calendar)
                return known[key] ?? TrafficDay(day: key, download: 0, upload: 0)
            }
        }
    }

    static func key(for date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        func padded(_ value: Int?, _ width: Int) -> String {
            let text = String(value ?? 0)
            return String(repeating: "0", count: max(0, width - text.count)) + text
        }
        return "\(padded(parts.year, 4))-\(padded(parts.month, 2))-\(padded(parts.day, 2))"
    }
}
