import SwiftUI
import SyncCore

/// One change: what, where, which way it went and when.
struct ActivityRow: View {
    var item: ActivityItem
    /// Name of this Mac in Syncthing, to call it "This Mac" instead.
    var thisDevice: String?

    var body: some View {
        HStack(spacing: 10) {
            FileIcon(name: path.name, isDirectory: item.isDirectory, size: 26).opacity(item.kind == .deleted ? 0.45 : 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: path.name)
                    .strikethrough(item.kind == .deleted)
                    .foregroundStyle(item.kind == .deleted ? .secondary : .primary)
                caption.font(.callout).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            Spacer(minLength: 12)
            direction.frame(width: 128, alignment: .leading)
            Text(item.time, format: .dateTime.hour().minute())
                .foregroundStyle(.secondary).monospacedDigit()
                .frame(width: 66, alignment: .trailing)
                .help(item.time.formatted(date: .complete, time: .standard))
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: path.name))
        .accessibilityValue(spoken)
    }

    /// Without the marks of a set-aside version: that it is one is said below the name.
    private var path: ItemPath { ItemPath(item.kind == .conflict ? ConflictName.original(item.path) : item.path) }
    private var location: String { path.location(in: item.folderName) }

    private var caption: Text {
        switch item.kind {
        case .changed: Text(verbatim: location)
        case .deleted: Text("Deleted · \(location)")
        case .failed: Text("\(mark("xmark.octagon.fill", Palette.critical)) \(reason) · \(location)")
        case .conflict: Text("\(mark("exclamationmark.triangle.fill", Palette.caution)) Changed on both sides · \(location)")
        }
    }

    /// Why it failed. Usually a full sentence, but here more follows after it.
    private var reason: String {
        guard let message = item.message, !message.isEmpty else { return String(localized: "Couldn’t be synced") }
        return message.hasSuffix(".") ? String(message.dropLast()) : message
    }

    private func mark(_ symbol: String, _ color: Color) -> Text { Text(Image(systemName: symbol)).foregroundStyle(color) }

    private var direction: some View {
        HStack(spacing: 6) {
            Image(systemName: item.direction == .incoming ? "arrow.down" : "arrow.up")
                .font(.callout.bold())
                .foregroundStyle(item.direction == .incoming ? Palette.download : Palette.upload)
            source.foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .help(explanation)
    }

    /// Whoever made the change.
    private var source: Text {
        guard let device = item.device else { return Text(verbatim: "") }
        return device == thisDevice ? Text("This Mac") : Text(verbatim: device)
    }

    private var explanation: Text {
        switch (item.direction, item.device) {
        case (.incoming, let device?): Text("Changed on \(device), sent to this Mac")
        case (.incoming, nil): Text("Sent to this Mac")
        // Whether it has reached every server is a different question.
        case (.outgoing, _): Text("Changed on this Mac")
        }
    }

    private var spoken: Text {
        let time = item.time.formatted(date: .omitted, time: .shortened)
        return switch item.kind {
        case .changed: Text("\(explanation), \(location), \(time)")
        case .deleted: Text("Deleted, \(explanation), \(location), \(time)")
        case .failed: Text("\(reason), \(location), \(time)")
        case .conflict: Text("Changed on both sides, \(location), \(time)")
        }
    }
}
