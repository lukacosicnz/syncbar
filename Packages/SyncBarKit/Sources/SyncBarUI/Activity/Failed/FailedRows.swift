import SwiftUI
import SyncCore

/// An item that can't be synced, and why.
struct FailedRow: View {
    var item: FailedItem
    @Environment(AppModel.self) private var model

    var body: some View {
        let path = ItemPath(item.path)
        HStack(spacing: 10) {
            FileIcon(name: path.name, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                NameAndLocation(name: path.name, location: path.parents)
                Text(item.reason).font(.callout).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
            }
            Spacer(minLength: 12)
            Button("Show in Finder", systemImage: "magnifyingglass") { Finder.reveal([model.snapshot.url(of: FileReference(folderID: item.folderID, path: item.path))].compactMap(\.self)) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Show in Finder")
        }
        .padding(.vertical, 3)
    }
}

/// A folder in which nothing is being synced at the moment.
struct StoppedFolderRow: View {
    var problem: Problem

    var body: some View {
        Card(tint: problem.severity == .critical ? Palette.critical : Palette.caution) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "xmark.octagon.fill").foregroundStyle(Palette.critical).font(.title3).accessibilityLabel("Error")
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(problem.title).fontWeight(.medium)
                        Text(problem.message).font(.callout).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    ProblemActions(problem: problem, limit: 3)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
