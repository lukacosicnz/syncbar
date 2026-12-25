import Foundation
import SyncCore

/// Traffic per day, ready for a chart: every day present, oldest first, today up to date.
nonisolated struct TrafficReport: Equatable {
    struct Day: Equatable, Identifiable {
        var date: Date
        var download: Int64
        var upload: Int64
        var id: Date { date }
        var total: Int64 { download + upload }
    }

    var days: [Day] = []

    /// - Parameter today: the live count, which is ahead of the saved history.
    init(history: [TrafficDay], today: TrafficDay, count: Int, now: Date = .now, calendar: Calendar = .current) {
        // Keys are written in the Gregorian calendar, whatever calendar the person uses.
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        func date(_ day: TrafficDay) -> Date? {
            let parts = day.day.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3 else { return nil }
            return gregorian.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
        }
        let known = Dictionary(history.compactMap { day in date(day).map { (gregorian.startOfDay(for: $0), day) } }) { $1 }
        let thisDay = gregorian.startOfDay(for: now)
        days = (0..<count).reversed().compactMap { ago in
            guard let start = gregorian.date(byAdding: .day, value: -ago, to: thisDay) else { return nil }
            let day = ago == 0 ? today : known[start]
            return Day(date: start, download: day?.download ?? 0, upload: day?.upload ?? 0)
        }
    }

    var download: Int64 { days.reduce(0) { $0 + $1.download } }
    var upload: Int64 { days.reduce(0) { $0 + $1.upload } }
    var isEmpty: Bool { days.allSatisfy { $0.total == 0 } }

    /// The day whose bar is nearest to `date`, for hovering.
    func day(nearest date: Date) -> Day? {
        // Bars are centred on noon.
        days.min { abs($0.date.timeIntervalSince(date) + 43_200) < abs($1.date.timeIntervalSince(date) + 43_200) }
    }
}
