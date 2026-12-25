import SwiftUI
import SyncCore

/// A file that is being transferred right now.
struct TransferRow: View {
    var file: FileTransfer
    var folder: String

    var body: some View {
        let path = ItemPath(file.path)
        HStack(spacing: 10) {
            FileIcon(name: path.name, size: 26)
            VStack(spacing: 5) {
                HStack(spacing: 8) {
                    NameAndLocation(name: path.name, location: path.location(in: folder))
                    Spacer(minLength: 12)
                    Text("\(Format.bytes(file.bytesDone)) of \(Format.bytes(file.bytesTotal))").foregroundStyle(.secondary).monospacedDigit().fixedSize()
                }
                TransferBar(fraction: file.fraction, color: Palette.download, height: 3)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: path.name))
        .accessibilityValue("\(file.fraction.formatted(.percent.precision(.fractionLength(0)))) of \(Format.bytes(file.bytesTotal)), \(path.location(in: folder))")
    }
}

/// A file in line.
struct PendingRow: View {
    var item: PendingItem
    var folder: String

    var body: some View {
        let path = ItemPath(item.path)
        HStack(spacing: 8) {
            FileIcon(name: path.name, size: 18).opacity(item.isDeletion ? 0.45 : 1)
            NameAndLocation(name: path.name, location: path.location(in: folder), isStruck: item.isDeletion)
            Spacer(minLength: 12)
            (item.isDeletion ? Text("Will be deleted") : Text(Format.bytes(item.bytes))).foregroundStyle(.secondary).monospacedDigit().fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: path.name))
        .accessibilityValue(item.isDeletion ? Text("Will be deleted, \(path.location(in: folder))") : Text("\(Format.bytes(item.bytes)), \(path.location(in: folder))"))
    }
}

/// A name with its place next to it. Without room for a useful part of the place, the name has the line to
/// itself.
struct NameAndLocation: View {
    var name: String
    var location: String
    var isStruck = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                label
                Text(verbatim: location).foregroundStyle(.secondary).frame(idealWidth: 80, maxWidth: .infinity, alignment: .leading)
            }
            label
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .help(location)
    }

    private var label: some View { Text(verbatim: name).strikethrough(isStruck).foregroundStyle(isStruck ? .secondary : .primary) }
}

/// Where a group is going, and how much of it there is.
struct PendingTitle: View {
    var group: PendingGroup

    var body: some View {
        GroupTitle {
            HStack(spacing: 6) {
                Image(systemName: group.server == nil ? "arrow.down" : "arrow.up").foregroundStyle(group.server == nil ? Palette.download : Palette.upload).accessibilityHidden(true)
                group.server == nil ? Text("To this Mac") : Text("To \(group.name)")
            }
        } accessory: { amount.monospacedDigit().contentTransition(.numericText()) }
    }

    private var amount: Text {
        // The list and Syncthing's numbers arrive separately. Never claim less than what is shown below.
        let count = max(group.total ?? 0, group.items.count)
        let bytes = max(group.bytes ?? 0, group.items.reduce(0) { $0 + $1.bytes })
        let items = count == 1 ? Text("1 item") : Text("\(count) items")
        return bytes > 0 ? Text("\(items) · \(Format.bytes(bytes))") : items
    }
}
