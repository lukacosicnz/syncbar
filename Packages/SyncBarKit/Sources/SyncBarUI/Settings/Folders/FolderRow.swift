import SwiftUI
import SyncCore

struct FolderRow: View {
    var folder: Folder
    @Environment(AppModel.self) private var model

    var body: some View {
        let activity = FolderActivity(folder, in: model.snapshot)
        HStack(spacing: 10) {
            FileIcon(name: folder.name, isDirectory: true, size: 32).opacity(folder.isPaused ? 0.5 : 1)
            VStack(alignment: .leading, spacing: 5) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 2) {
                    GridRow {
                        Text(verbatim: folder.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                        StatusLabel(text: activity.text, tone: activity.tone).monospacedDigit().lineLimit(1).gridColumnAlignment(.trailing)
                    }
                    GridRow {
                        Text(verbatim: folder.displayPath).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                        Text(verbatim: folder.contentsText ?? "").monospacedDigit().lineLimit(1).fixedSize()
                    }
                    .foregroundStyle(.secondary)
                }
                .font(.subheadline)
                if let progress = activity.progress { ProgressView(value: progress).controlSize(.small).accessibilityHidden(true) }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
