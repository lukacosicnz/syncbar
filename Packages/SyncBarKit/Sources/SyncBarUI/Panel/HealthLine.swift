import ServerSetup
import SwiftUI
import SyncCore

/// How busy a server is, in one line. It's as long as ever while nothing is known yet.
struct HealthLine: View {
    var health: ServerHealth?

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 0) {
                Text("CPU ")
                // As wide as it usually gets, so that the rest stays in place while this changes.
                Text(verbatim: "00%").hidden().overlay(alignment: .leading) { Text(verbatim: health?.processorText ?? "…").fixedSize() }
            }
            Text("Memory \(health?.memoryText ?? "…")")
            if let battery = health?.battery { BatteryLabel(battery: battery) }
        }
        .monospacedDigit()
        .lineLimit(1)
    }
}

struct BatteryLabel: View {
    var battery: ServerHealth.Battery

    var body: some View {
        HStack(spacing: 3) {
            let symbol = Image(systemName: battery.symbol).symbolRenderingMode(.monochrome)
            Group { if battery.isLow { symbol.foregroundStyle(StatusTone.critical.color) } else { symbol } }.imageScale(.large)
            Text(verbatim: battery.levelText)
            // Nothing means that it's running on the battery.
            if battery.power != .discharging { Image(systemName: battery.power == .charging ? "bolt.fill" : "powerplug.fill").imageScale(.small) }
        }
    }
}

extension ServerHealth {
    /// Not known at the first look.
    var processorText: String { processor.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "…" }
    var memoryText: String { Format.memory(memoryUsed, of: memoryTotal) }

    var spoken: String {
        var parts = ["memory \(memoryText)"]
        if processor != nil { parts.insert("CPU \(processorText)", at: 0) }
        if let battery { parts.append("battery \(battery.levelText), \(battery.powerText)") }
        return parts.joined(separator: ", ")
    }
}

extension ServerHealth.Battery {
    var levelText: String { level.formatted(.percent.precision(.fractionLength(0))) }
    var powerText: String {
        switch power {
        case .charging: String(localized: "charging")
        case .discharging: String(localized: "not plugged in")
        case .pluggedIn: String(localized: "plugged in")
        }
    }
    var isLow: Bool { power == .discharging && level < 0.2 }
    /// The symbol comes in five sizes of fill.
    fileprivate var symbol: String { "battery.\(Int((level * 4).rounded()) * 25)percent" }
}

/// What is known about a server right now.
struct HealthReport {
    private(set) var health: ServerHealth?
    private(set) var failure: String?
    private var date = Date.distantPast

    /// Older numbers are only good for the moment until there are new ones.
    var isRecent: Bool { -date.timeIntervalSinceNow < 60 }

    mutating func note(_ new: ServerHealth) {
        // The first look can't tell about the processor. The next one is a moment away, so what was known stays.
        let processor = new.processor ?? health?.processor
        health = new
        health?.processor = processor
        (failure, date) = (nil, .now)
    }
    mutating func note(_ error: any Error) { (health, failure) = (nil, error.localizedDescription) }
}
