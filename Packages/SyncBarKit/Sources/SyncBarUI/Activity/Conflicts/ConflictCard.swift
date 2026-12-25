import AppKit
import SwiftUI
import SyncCore

/// Two versions of a file side by side, each with the button that keeps it.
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
                    Button(file.hasBoth ? "Show Both in Finder" : "Show in Finder", systemImage: "folder") { Finder.reveal(files.compactMap { model.snapshot.url(of: $0) }) }.disabled(files.isEmpty)
                }
                .padding(12)
                Divider()
                HStack(alignment: .top, spacing: 0) {
                    version(Text("Current version"), file.current, of: file.currentFile, open: "Open the current version") {
                        if file.hasBoth { Button("Keep Current…") { decide(.keepCurrent) } }
                    }
                    Divider()
                    version(Text("Other version"), file.other, of: file.otherFile, open: "Open the other version") {
                        Button("Use the Other Version…") { decide(.useConflictCopy) }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: path.name))
    }

    /// The files that are here.
    private var files: [FileReference] { (file.current.changedAt == nil ? [] : [file.currentFile]) + (file.other.changedAt == nil ? [] : [file.otherFile]) }

    private func version(_ title: Text, _ version: ConflictedFile.Version, of reference: FileReference, open: LocalizedStringKey, @ViewBuilder button: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                title.fontWeight(.medium)
                detail(version).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            // Nothing can be done here with a file that's missing, because it was deleted or hasn't arrived yet.
            if version.changedAt != nil {
                HStack(spacing: 8) {
                    button()
                    Button("Open") { if let url = model.snapshot.url(of: reference) { NSWorkspace.shared.open(url) } }
                        .help(open)
                        .accessibilityLabel(open)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detail(_ version: ConflictedFile.Version) -> Text {
        guard let date = version.changedAt else { return Text("Not on this Mac") }
        guard let origin = version.origin(thisDevice: thisDevice) else { return Text("Changed \(Self.date(date))") }
        return Text("Changed on \(origin), \(Self.date(date))")
    }

    /// "today at 10:15 AM" or "Dec 3, 2026 at 10:15 AM".
    private static func date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        formatter.formattingContext = .middleOfSentence
        return formatter.string(from: date)
    }
}
