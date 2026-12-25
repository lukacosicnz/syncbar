import Foundation

/// Numbers and dates as shown everywhere in the app.
public enum Format {
    public static func bytes(_ count: Int64) -> String {
        max(0, count).formatted(.byteCount(style: .file, allowedUnits: .all, spellsOutZero: false))
    }

    /// "2.3/30 GB". Memory is counted in powers of two, so a server with 32 GB has 32 GB.
    public static func memory(_ used: Int64, of total: Int64) -> String {
        let isSmall = total < 1 << 30, unit = Double(isSmall ? 1 << 20 : 1 << 30), digits = isSmall ? 0 : 1
        // "3 GB" rather than "3.0 GB", but the part in use keeps its place after the point: it moves.
        let (part, whole) = (Double(max(0, used)) / unit, Double(max(0, total)) / unit)
        return part.formatted(.number.precision(.fractionLength(digits))) + "/" + whole.formatted(.number.precision(.fractionLength(0...digits))) + (isSmall ? " MB" : " GB")
    }

    /// "1.2 MB/s", or "9.6 Mbit/s" for people who compare with their internet plan.
    public static func rate(_ bytesPerSecond: Double, inBits: Bool = false) -> String {
        let value = max(0, bytesPerSecond)
        if !inBits {
            // Below a kilobyte the exact number is noise (keep-alives, index chatter).
            return value < 1000 ? "0 KB/s" : bytes(Int64(value)) + "/s"
        }
        let bits = value * 8
        for (unit, size) in [("Gbit/s", 1e9), ("Mbit/s", 1e6)] where bits >= size {
            return (bits / size).formatted(.number.precision(.fractionLength(bits / size < 10 ? 1 : 0))) + " " + unit
        }
        return (bits / 1000).formatted(.number.precision(.fractionLength(0))) + " kbit/s"
    }

    /// A deliberately coarse estimate: precise-looking countdowns that jump around are worse than none.
    public static func remaining(_ seconds: TimeInterval) -> String {
        switch seconds {
        case ..<10: return "a few seconds"
        case ..<60: return "less than a minute"
        case ..<3600:
            let minutes = Int((seconds / 60).rounded())
            return minutes >= 60 ? "about 1 hr" : "about \(minutes) min"
        case ..<86_400:
            let total = Int((seconds / 300).rounded()) * 5
            let (hours, minutes) = (total / 60, total % 60)
            return hours >= 24 ? "about a day" : minutes == 0 ? "about \(hours) hr" : "about \(hours) hr \(minutes) min"
        default:
            let days = Int((seconds / 86_400).rounded())
            return days <= 1 ? "about a day" : days > 30 ? "more than a month" : "about \(days) days"
        }
    }

    public static func ago(_ date: Date, now: Date = .now) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: now)
    }

    /// "at 3:30 PM", "tomorrow at 9:00 AM" or "Monday at 9:00 AM".
    public static func clock(_ date: Date, now: Date = .now) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return "at \(time)" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) { return "tomorrow at \(time)" }
        return "\(date.formatted(.dateTime.weekday(.wide))) at \(time)"
    }
}
