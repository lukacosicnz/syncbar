import SwiftUI
import SyncCore

/// Everything about one folder.
struct FolderPage: View {
    var folderID: String

    @Environment(AppModel.self) private var model
    @State private var pending = PendingEdit<FolderDraft>()
    @State private var removing: Folder?
    /// Protects the encrypted copies; `nil` if there never were any.
    @State private var password: String?
    /// Typed by the person for the first encrypted copy.
    @State private var ownPassword: String?

    var body: some View {
        if let folder = model.snapshot.folder(folderID) {
            let draft = draft(folder)
            PaneForm {
                StatusNotice()
                FolderOverview(folder: folder)
                problems
                Group {
                    FolderSharingSections(folder: folder, draft: draft, password: password, ownPassword: $ownPassword)
                    FolderHistorySection(folder: folder, versioning: draft.binding(\.settings.versioning))
                    FolderIgnoreSection(folderID: folder.id)
                    FolderHandoffSection(folder: folder)
                    FolderAdvancedSection(folder: folder, settings: draft.binding(\.settings))
                    RemovalFooter(title: "Remove Folder…", explanation: whatStays(folder)) { removing = folder }
                }
                .disabled(!model.canEditSyncing)
            }
            .task(id: folder.encryptedFor) { password = try? await model.service.encryptionPassword(folderID) }
            .toolbar { ToolbarItemGroup(placement: .primaryAction) { FolderCommands(folder: folder) } }
            .folderRemoval($removing)
        } else {
            ContentUnavailableView("Folder Not Found", systemImage: "questionmark.folder", description: Text("It may have been removed in another window."))
        }
    }

    private func whatStays(_ folder: Folder) -> LocalizedStringKey {
        switch folder.sharedWith.count {
        case 0: "The files stay on this Mac."
        case 1: "The files stay on this Mac and on the server."
        default: "The files stay on this Mac and on your servers."
        }
    }

    @ViewBuilder private var problems: some View {
        let problems = model.snapshot.problems.filter { $0.folderID == folderID }
        if !problems.isEmpty {
            Section { ForEach(problems) { ProblemRow(problem: $0, page: .folder(folderID)) } }
        }
    }

    private func draft(_ folder: Folder) -> LiveDraft<FolderDraft> {
        LiveDraft(FolderDraft(folder), pending: pending, current: { model.snapshot.folder(folderID).map(FolderDraft.init) }) { draft in
            var draft = draft
            draft.encryptionPassword = folder.encryptedFor.isEmpty ? ownPassword : nil
            return await model.perform(.folder(folderID), failureTitle: "Couldn’t save the change") { [draft] in try await $0.updateFolder(draft) }
        }
    }
}

private struct FolderOverview: View {
    var folder: Folder
    @Environment(AppModel.self) private var model

    var body: some View {
        let activity = FolderActivity(folder, in: model.snapshot)
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    FileIcon(name: folder.name, isDirectory: true, size: 48).opacity(folder.isPaused ? 0.5 : 1)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: folder.name).font(.title2.weight(.semibold)).lineLimit(2)
                        Text(verbatim: folder.displayPath).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(folder.path)
                        StatusLabel(text: activity.text, tone: activity.tone).monospacedDigit()
                    }
                }
                if let progress = activity.progress { ProgressView(value: progress).accessibilityLabel("Share of the folder that is in sync") }
            }
            .padding(.vertical, 4)

            LabeledContent("Contents") { Text(verbatim: folder.contentsText ?? "Not known yet").monospacedDigit() }
            if let lastScan = folder.lastScan { LabeledContent("Last checked for changes") { AgoText(date: lastScan) } }
            if let change = folder.lastChange {
                LabeledContent("Latest change from the server") {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(verbatim: change.wasDeleted ? "\(change.name) deleted" : change.name).lineLimit(1).truncationMode(.middle)
                        AgoText(date: change.at).font(.subheadline)
                    }
                }
            }
        }
    }
}
