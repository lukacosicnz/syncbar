import SwiftUI
import SyncCore

/// Progress, speed and time left, above the list and always in view.
struct RemainingHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let snapshot = model.snapshot, transfer = snapshot.transfer
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                StatusEmblem(snapshot: snapshot, size: 36)
                VStack(alignment: .leading, spacing: 1) {
                    Text(snapshot.headline).font(.headline)
                    Text(snapshot.detail()).font(.callout).foregroundStyle(.secondary)
                }
                .monospacedDigit()
                .contentTransition(.numericText())
                .accessibilityElement(children: .combine)
                Spacer()
                if model.primaryAction == .resume {
                    Button("Resume Syncing") { Task { await model.resume() } }.disabled(model.isRunning(.pausing))
                } else if snapshot.servers.contains(where: \.isConnected) {
                    HStack(spacing: 16) {
                        SpeedLabel(direction: .incoming, bytesPerSecond: transfer.downloadRate)
                        SpeedLabel(direction: .outgoing, bytesPerSecond: transfer.uploadRate)
                    }
                }
            }
            if let progress = transfer.progress, transfer.isActive {
                TransferBar(fraction: progress, color: transfer.downloadRemaining >= transfer.uploadRemaining ? Palette.download : Palette.upload)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 12)
        .animation(.smooth(duration: 0.3), value: snapshot.headline)
    }
}

struct SpeedLabel: View {
    var direction: ActivityItem.Direction
    var bytesPerSecond: Double
    @Environment(AppModel.self) private var model

    var body: some View {
        let rate = Format.rate(bytesPerSecond, inBits: model.settings.showsSpeedInBits)
        HStack(spacing: 4) {
            Image(systemName: direction == .incoming ? "arrow.down" : "arrow.up").font(.callout.bold()).foregroundStyle(direction == .incoming ? Palette.download : Palette.upload)
            Text(rate).monospacedDigit().contentTransition(.numericText()).fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(direction == .incoming ? "Download speed" : "Upload speed")
        .accessibilityValue(rate)
    }
}
