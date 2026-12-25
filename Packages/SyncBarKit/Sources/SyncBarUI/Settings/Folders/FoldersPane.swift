import SwiftUI
import SyncCore

struct FoldersPane: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigator.self) private var navigator
    @State private var removing: Folder?
    @State private var isDropTarget = false

    var body: some View {
        let snapshot = model.snapshot
        PaneForm {
            StatusNotice()
            FolderOffers()
            if !snapshot.folders.isEmpty {
                Section {
                    ForEach(snapshot.folders) { folder in
                        PageRow { navigator.open(.folder(folder.id)) } content: { FolderRow(folder: folder) }
                            .contextMenu {
                                FolderCommands(folder: folder)
                                Divider()
                                Button("Remove…", systemImage: "trash", role: .destructive) { removing = folder }.disabled(!model.canEditSyncing)
                            }
                    }
                } footer: {
                    Text(verbatim: "\(Format.bytes(snapshot.totalBytes)) in \(snapshot.folders.count == 1 ? "1 folder" : "\(snapshot.folders.count) folders")").monospacedDigit()
                }
            }
            // Also without any folder: this is how the last one comes back.
            DismissedFolders()
        }
        .overlay { if isEmpty { NoFolders() } }
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.tint, lineWidth: 3).padding(8).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard model.canEditSyncing, let folder = urls.first(where: \.isFolder) else { return false }
            navigator.present(.addFolder(path: folder.path(percentEncoded: false)))
            return true
        } isTargeted: { isDropTarget = $0 && model.canEditSyncing }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Add Folder…", systemImage: "plus") { navigator.present(.addFolder(path: nil)) }
                    .keyboardShortcut("n")
                    .help("Add a folder")
                    .disabled(!model.canEditSyncing)
            }
        }
        .folderRemoval($removing)
    }

    private var isEmpty: Bool {
        let snapshot = model.snapshot
        return snapshot.engine.isRunning && snapshot.folders.isEmpty && snapshot.dismissedFolders.isEmpty && !snapshot.requests.contains(where: \.isFolder)
    }
}

/// Folders that a server offers and this Mac doesn't have yet.
private struct FolderOffers: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigator.self) private var navigator

    var body: some View {
        let offers = model.snapshot.requests.filter(\.isFolder)
        if !offers.isEmpty {
            Section("Offered to this Mac") {
                ForEach(offers) { offer in
                    if case .folder(let id, let label, _, let server, let isEncrypted) = offer {
                        NoticeRow(look: .symbol("folder.fill", .active), title: Text(verbatim: label.isEmpty ? id : label),
                                  message: Text(isEncrypted ? "\(server) has an encrypted copy of this folder. With its password you get the files back." : "\(server) wants to share this folder with you.")) {
                            HStack(spacing: 8) {
                                Button("Add…") { navigator.present(.acceptFolder(offer)) }
                                Button("Dismiss") { Task { await model.perform(.request(offer.id), failureTitle: "Couldn’t dismiss the request") { try await $0.dismiss(offer) } } }
                            }
                            .disabled(model.isRunning(.request(offer.id)))
                        }
                    }
                }
            }
        }
    }
}

/// The way back for a folder that was removed or dismissed here, as long as a server still has it.
private struct DismissedFolders: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigator.self) private var navigator

    var body: some View {
        let folders = model.snapshot.dismissedFolders
        if !folders.isEmpty {
            Section {
                ForEach(folders) { offer in
                    if case .folder(let id, let label, _, let server, let isEncrypted) = offer {
                        LabeledContent {
                            Button("Add…") { navigator.present(.acceptFolder(offer)) }.disabled(!model.canEditSyncing)
                        } label: {
                            Text(verbatim: label.isEmpty ? id : label)
                            Text(isEncrypted ? "Encrypted copy on \(server)" : "On \(server)")
                        }
                    }
                }
            } header: {
                Text("Not on this Mac")
            } footer: {
                Text("You removed or dismissed these folders, but the servers would still share them with this Mac.")
            }
        }
    }
}

private struct NoFolders: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigator.self) private var navigator
    @Environment(WindowRouter.self) private var router

    var body: some View {
        if model.snapshot.servers.isEmpty {
            ContentUnavailableView {
                Label("Add a Server First", systemImage: "server.rack")
            } description: {
                Text("Folders on this Mac are kept in sync with a server of yours.")
            } actions: {
                Button("Add Server…") { router.openSetup(.server) }.buttonStyle(.borderedProminent)
            }
        } else {
            ContentUnavailableView {
                Label("No Folders Yet", systemImage: "folder")
            } description: {
                Text("Choose a folder to keep in sync with \(model.snapshot.servers.map(\.name).formatted(.list(type: .and))), or drag one here from Finder.")
            } actions: {
                Button("Add Folder…") { navigator.present(.addFolder(path: nil)) }.buttonStyle(.borderedProminent)
            }
        }
    }
}
