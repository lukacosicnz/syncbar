import SwiftUI
import SyncCore

/// Speeds and the last two minutes while something is moving; today's totals otherwise.
struct ThroughputCard: View {
    @Environment(AppModel.self) private var model
    /// The moment under the pointer. The numbers above the chart then belong to it.
    @State private var inspected: RateSample?

    static func showsChart(_ snapshot: SyncSnapshot) -> Bool {
        // Keep-alives and index chatter are a few hundred bytes a second.
        snapshot.status == .syncing || snapshot.transfer.history.contains { $0.download + $0.upload > 30_000 }
    }

    var body: some View {
        let transfer = model.snapshot.transfer
        Card {
            if Self.showsChart(model.snapshot) {
                VStack(spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Speed(direction: .incoming, value: inspected?.download ?? transfer.downloadRate, isProminent: true)
                        Spacer()
                        if let inspected {
                            Text(verbatim: Self.age(inspected.time)).font(.caption).foregroundStyle(.secondary).monospacedDigit().transition(.opacity)
                            Spacer()
                        }
                        Speed(direction: .outgoing, value: inspected?.upload ?? transfer.uploadRate, isProminent: true)
                    }
                    ThroughputChart(samples: transfer.history, inspected: $inspected).frame(height: 66)
                    if let file = transfer.activeFiles.first { CurrentFile(file: file, others: transfer.activeFiles.count - 1) }
                }
            } else {
                HStack(spacing: 14) {
                    Text("Today").foregroundStyle(.secondary)
                    Spacer()
                    if model.snapshot.isSlowModeActive {
                        Image(systemName: "tortoise.fill").foregroundStyle(.secondary).help("Slow mode is on").accessibilityLabel("Slow mode is on")
                    }
                    Amount(direction: .incoming, bytes: model.snapshot.trafficToday.download)
                    Amount(direction: .outgoing, bytes: model.snapshot.trafficToday.upload)
                }
                .font(.subheadline)
            }
        }
    }

    private static func age(_ time: Date) -> String {
        let seconds = Int(Date.now.timeIntervalSince(time).rounded())
        return seconds < 3 ? "now" : seconds < 60 ? "\(seconds) s ago" : "\(seconds / 60) min \(seconds % 60) s ago"
    }
}

/// An arrow in the colour of its direction; the number itself stays in the text colour.
struct DirectionArrow: View {
    var direction: ActivityItem.Direction
    var body: some View {
        Image(systemName: direction == .incoming ? "arrow.down" : "arrow.up")
            .fontWeight(.bold).imageScale(.small)
            .foregroundStyle(direction == .incoming ? Palette.download : Palette.upload)
            .accessibilityHidden(true)
    }
}

struct Speed: View {
    var direction: ActivityItem.Direction
    var value: Double
    var isProminent = false
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            DirectionArrow(direction: direction)
            Text(Format.rate(value, inBits: model.settings.showsSpeedInBits)).monospacedDigit().contentTransition(.numericText())
        }
        .font(isProminent ? .headline : .subheadline)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(direction == .incoming ? "Download" : "Upload") \(Format.rate(value, inBits: model.settings.showsSpeedInBits))")
        .accessibilityAddTraits([.isStaticText, .updatesFrequently])
    }
}

private struct Amount: View {
    var direction: ActivityItem.Direction
    var bytes: Int64
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            DirectionArrow(direction: direction)
            Text(Format.bytes(bytes)).monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(direction == .incoming ? "Downloaded" : "Uploaded") today: \(Format.bytes(bytes))")
        .accessibilityAddTraits(.isStaticText)
    }
}

private struct CurrentFile: View {
    var file: FileTransfer
    var others: Int

    var body: some View {
        HStack(spacing: 8) {
            FileIcon(name: file.path, size: 20)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(verbatim: name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(verbatim: "\(Format.bytes(file.bytesDone)) of \(Format.bytes(file.bytesTotal))").foregroundStyle(.secondary).monospacedDigit().lineLimit(1).layoutPriority(1)
                }
                ProgressTrack(value: file.fraction, color: Palette.download)
            }
        }
        .font(.caption)
        .help(file.path)
        .accessibilityElement(children: .combine)
    }

    private var name: String {
        let own = file.path.split(separator: "/").last.map(String.init) ?? file.path
        return others > 0 ? "\(own) + \(others) more" : own
    }
}

/// A thin progress line in the colour of the direction it belongs to.
struct ProgressTrack: View {
    var value: Double
    var color: Color
    var body: some View {
        GeometryReader { proxy in
            Capsule().fill(.primary.opacity(0.1))
            Capsule().fill(color).frame(width: max(3, proxy.size.width * min(1, max(0, value))))
        }
        .frame(height: 3)
        .animation(.smooth(duration: 0.6), value: value)
        .accessibilityHidden(true)
    }
}
