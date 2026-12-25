import Foundation
import SyncCore

/// The changes of one calendar day.
nonisolated struct ActivityDay: Identifiable, Equatable {
    var start: Date
    var items: [ActivityItem]
    var id: Date { start }

    /// - Parameter items: newest first, the way the snapshot has them.
    static func grouping(_ items: [ActivityItem], by filter: ActivityFilter, calendar: Calendar = .current) -> [ActivityDay] {
        var days: [ActivityDay] = []
        for item in items where filter.matches(folderID: item.folderID, path: item.path) {
            if let last = days.last, item.time >= last.start { days[days.count - 1].items.append(item) }
            else { days.append(ActivityDay(start: calendar.startOfDay(for: item.time), items: [item])) }
        }
        return days
    }

    func title(calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(start) { return String(localized: "Today") }
        if calendar.isDateInYesterday(start) { return String(localized: "Yesterday") }
        return start.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }
}
