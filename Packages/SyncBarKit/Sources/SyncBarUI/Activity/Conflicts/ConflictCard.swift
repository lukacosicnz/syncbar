import AppKit
import SwiftUI
import SyncCore

struct ConflictCard: View {
    var file: ConflictedFile
    var thisDevice: String?
    var decide: (ConflictChoice) -> Void

    @Environment(AppModel.self) private var model

    var body: some View {
        let path = ItemPath(file.path)
        Card(padding: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    FileIcon(name: path.name, size: 30)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: path.name).font(.headline)
                        Text(verbatim: path.location(in: file.folderName)).font(.callout).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .truncationMode(.middle)
                    Spacer(minLength: 12)
                    Button(file.hasBoth ? "Show Both in Finder" : "Show in Finder", systemImage: "folder") {
                        Finder.reveal(file.availableFiles.compactMap { model.snapshot.url(of: $0) })
                    }.disabled(file.availableFiles.isEmpty)
                }
                .padding(12)
                Divider()
                HStack(alignment: .top, spacing: 0) {
                    version("Current file", file.current, of: file.currentFile, open: "Open the current file")
                    Divider()
                    version("Conflict copy", file.other, of: file.otherFile, open: "Open the conflict copy")
                }
                .fixedSize(horizontal: false, vertical: true)
                Divider()
                actions.padding(12)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: path.name))
    }

    @ViewBuilder private var actions: some View {
        if file.hasBoth {
            HStack {
                Button("Trash Conflict Copy…") { decide(.keepCurrent) }
                    .help("Keep the current file and move the conflict copy to this Mac’s Trash")
                Button("Replace Current File…") { decide(.useConflictCopy) }
                    .help("Move the current file to this Mac’s Trash and put the conflict copy in its place")
                Spacer()
                Button("Keep Both…") { decide(.keepBoth) }
                    .buttonStyle(.borderedProminent)
                    .help("Give the copy a new name and keep both files side by side")
            }
        } else {
            HStack(spacing: 12) {
                Label {
                    if file.other.changedAt == nil {
                        Text("The conflict copy isn’t available here. Wait for sync to finish, then refresh.")
                    } else {
                        Text("Only the conflict copy is available here. Check the other devices first. Restoring can bring back a deleted file.")
                    }
                } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.caution) }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if file.other.changedAt != nil {
                    Button("Restore Original Name…") { decide(.useConflictCopy) }
                }
            }
        }
    }

    private func version(_ title: LocalizedStringKey, _ version: ConflictedFile.Version, of reference: FileReference, open: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).fontWeight(.medium)
                Spacer()
                if version.changedAt != nil {
                    Button("Open") { if let url = model.snapshot.url(of: reference) { Finder.open(url) } }
                        .controlSize(.small)
                        .accessibilityLabel(open)
                }
            }
            if let date = version.changedAt {
                if let origin = version.origin(thisDevice: thisDevice) {
                    Text("Changed on \(origin)").lineLimit(1).truncationMode(.middle)
                }
                HStack(spacing: 5) {
                    Text(Self.date(date))
                    if let bytes = version.bytes { Text("· \(bytes.formatted(.byteCount(style: .file)))") }
                }
                .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Unavailable on this Mac").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
    }
}
