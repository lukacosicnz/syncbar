import AppKit
import SwiftUI
import SyncCore

struct FolderList: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router

    var body: some View {
        PanelSection(title: "Folders") {
            ForEach(model.snapshot.folders) { FolderPanelRow(folder: $0) }
        } accessory: {
            Text(Format.bytes(model.snapshot.totalBytes)).font(.subheadline).foregroundStyle(.secondary).monospacedDigit().help("Everything that is kept in sync")
            IconButton("Add a Folder…", systemImage: "plus") { router.openSettings(.folders, .addFolder(path: nil)) }
        }
    }
}

private struct FolderPanelRow: View {
    var folder: Folder
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router

    var body: some View {
        let activity = FolderActivity(folder, in: model.snapshot)
        PanelRow(label: folder.name, value: [activity.text, folder.totalBytes > 0 ? Format.bytes(folder.totalBytes) : nil].compactMap(\.self).joined(separator: ", "), action: reveal) { isActive in
            HStack(spacing: 10) {
                FileIcon(name: folder.name, isDirectory: true, size: 26).opacity(folder.isPaused ? 0.5 : 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: folder.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    if let progress = activity.progress {
                        TransferBar(fraction: progress, color: folder.neededBytes > 0 || folder.neededItems > 0 ? Palette.download : Palette.upload, height: 3)
                    }
                    status(activity)
                }
                Spacer(minLength: 6)
                if isActive { controls } else if folder.totalBytes > 0 {
                    Text(Format.bytes(folder.totalBytes)).font(.subheadline).foregroundStyle(.secondary).monospacedDigit().fixedSize()
                }
            }
        } actions: {
            FolderMenu(folder: folder)
        }
        .help(folder.displayPath)
    }

    private func status(_ activity: FolderActivity) -> some View {
        HStack(spacing: 4) {
            switch activity.tone {
            case .good: Image(systemName: "checkmark").fontWeight(.bold).foregroundStyle(Palette.good).imageScale(.small)
            case .caution, .critical: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(activity.tone.color).imageScale(.small)
            case .active, .neutral: EmptyView()
            }
            Text(verbatim: activity.text).lineLimit(1).monospacedDigit()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var controls: some View {
        HStack(spacing: 2) {
            IconButton("Show in Finder", systemImage: "magnifyingglass") { reveal() }
            Group {
                IconButton("Check for Changes", systemImage: "arrow.clockwise") { Task { await model.rescan(folder.id) } }.disabled(folder.isPaused)
                IconButton(folder.isPaused ? "Resume This Folder" : "Pause This Folder", systemImage: folder.isPaused ? "play.fill" : "pause.fill") { FolderMenu.setPaused(!folder.isPaused, folder.id, model) }
            }
            .disabled(model.isRunning(.folder(folder.id)) || !model.snapshot.engine.isRunning)
        }
    }

    private func reveal() {
        router.closePanel()
        NSWorkspace.shared.open(folder.url)
    }
}

struct FolderMenu: View {
    var folder: Folder
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router

    static func setPaused(_ paused: Bool, _ id: String, _ model: AppModel) {
        Task { await model.perform(.folder(id), failureTitle: paused ? "Couldn’t pause the folder" : "Couldn’t resume the folder") { try await $0.setFolder(id, paused: paused) } }
    }

    var body: some View {
        Button("Open in Finder") {
            router.closePanel()
            NSWorkspace.shared.open(folder.url)
        }
        Divider()
        Group {
            Button("Check for Changes") { Task { await model.rescan(folder.id) } }.disabled(folder.isPaused)
            Button(folder.isPaused ? "Resume This Folder" : "Pause This Folder") { Self.setPaused(!folder.isPaused, folder.id, model) }
        }
        .disabled(!model.snapshot.engine.isRunning)
        Divider()
        Button("Ignore Patterns…") { router.openSettings(.folders, .ignorePatterns(folderID: folder.id)) }.disabled(!model.snapshot.engine.isRunning)
        Button("Git Handoff…") { router.openSettings(.folders, .gitHandoff(folderID: folder.id)) }
        Button("Folder Settings…") { router.openSettings(.folders, .folder(folder.id)) }
    }
}
