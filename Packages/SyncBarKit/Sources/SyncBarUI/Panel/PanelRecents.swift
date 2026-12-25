import SwiftUI
import SyncCore

/// The last few files that came or went.
struct PanelRecents: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router

    var body: some View {
        PanelSection(title: "Recent") {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                VStack(spacing: 0) {
                    ForEach(model.snapshot.activity.prefix(3)) { RecentRow(item: $0, now: context.date) }
                }
            }
        } accessory: {
            Button("Show All") { router.openActivity(.recent) }.buttonStyle(.plain).font(.subheadline).foregroundStyle(.secondary).frame(height: 24).padding(.trailing, 4)
        }
    }
}

private struct RecentRow: View {
    var item: ActivityItem
    var now: Date
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router

    var body: some View {
        PanelRow(label: "\(verb) \(item.fileName)", value: "\(item.folderName), \(Format.ago(item.time, now: now))", action: open) { _ in
            HStack(spacing: 10) {
                FileIcon(name: item.path, isDirectory: item.isDirectory, size: 22).frame(width: 26).saturation(item.kind == .deleted ? 0 : 1).opacity(item.kind == .deleted ? 0.6 : 1)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: item.fileName).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: "\(item.folderName), \(Format.ago(item.time, now: now))").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                mark
            }
        } actions: {
            FileActions(files: [file])
        }
        .help(item.message ?? item.path)
    }

    private var file: FileReference { FileReference(folderID: item.folderID, path: item.path, isMissing: item.kind == .deleted) }

    @ViewBuilder private var mark: some View {
        switch item.kind {
        case .changed: DirectionArrow(direction: item.direction)
        case .deleted: Image(systemName: "trash").imageScale(.small).foregroundStyle(.secondary)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").imageScale(.small).foregroundStyle(Palette.caution)
        case .conflict: Image(systemName: "arrow.trianglehead.branch").imageScale(.small).foregroundStyle(Palette.caution)
        }
    }

    private var verb: String {
        switch item.kind {
        case .changed: item.direction == .incoming ? "Received" : "Changed here:"
        case .deleted: "Deleted"
        case .failed: "Couldn’t sync"
        case .conflict: "Conflict in"
        }
    }

    private func open() {
        switch item.kind {
        case .failed: router.openActivity(.failed)
        case .conflict: router.openActivity(.conflicts)
        case .changed, .deleted:
            guard let url = model.snapshot.url(of: file) else { return }
            router.closePanel()
            Finder.reveal([url])
        }
    }
}
