import Foundation
import SyncCore

/// The changes of one calendar day.
nonisolated struct ActivityDay: Identifiable, Equatable {
    var start: Date
    var items: [ActivityItem]
    /// Kept here, because at midnight nothing else about a day changes.
    var title: String
    var id: Date { start }

    /// - Parameter items: newest first, the way the snapshot has them.
    static func grouping(_ items: [ActivityItem], by filter: ActivityFilter, calendar: Calendar = .current) -> [ActivityDay] {
        var days: [ActivityDay] = []
        for item in items where filter.matches(folderID: item.folderID, path: item.path) {
            if let last = days.last, item.time >= last.start { days[days.count - 1].items.append(item) }
            else { days.append(ActivityDay(start: calendar.startOfDay(for: item.time), items: [item], title: title(of: item.time, calendar))) }
        }
        return days
    }

    private static func title(of date: Date, _ calendar: Calendar) -> String {
        if calendar.isDateInToday(date) { return String(localized: "Today") }
        if calendar.isDateInYesterday(date) { return String(localized: "Yesterday") }
        return date.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }
}
