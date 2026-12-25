import AppKit
import SwiftUI
import SyncCore
import SyncthingKit

/// What can be done with a folder, for its context menu and the toolbar of its page.
struct FolderCommands: View {
    var folder: Folder
    @Environment(AppModel.self) private var model

    var body: some View {
        Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([folder.url]) }
            .help("Show in Finder")
        Group {
            Button("Check for Changes", systemImage: "arrow.clockwise") { Task { await model.rescan(folder.id) } }
                .help("Check for changes now")
                .disabled(folder.isPaused)
            Button(folder.isPaused ? "Resume" : "Pause", systemImage: folder.isPaused ? "play" : "pause", action: togglePause)
                .help(folder.isPaused ? "Resume syncing this folder" : "Pause syncing this folder")
        }
        .disabled(!model.canEditSyncing || model.isRunning(.folder(folder.id)))
    }

    private func togglePause() {
        let (id, pause) = (folder.id, !folder.isPaused)
        Task {
            await model.perform(.folder(id), failureTitle: pause ? "Couldn’t pause “\(folder.name)”" : "Couldn’t resume “\(folder.name)”") { try await $0.setFolder(id, paused: pause) }
        }
    }
}

extension View {
    /// Asks before a folder stops syncing, and says what happens to the files.
    func folderRemoval(_ folder: Binding<Folder?>) -> some View { modifier(FolderRemoval(folder: folder)) }
}

private struct FolderRemoval: ViewModifier {
    @Binding var folder: Folder?
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigator.self) private var navigator

    func body(content: Content) -> some View {
        content.confirmationDialog("Stop syncing “\(folder?.name ?? "")”?", isPresented: Binding { folder != nil } set: { if !$0 { folder = nil } }, presenting: folder) { folder in
            if !folder.encryptedFor.isEmpty { Button("Copy Password and Stop Syncing") { remove(folder, copyingPassword: true) } }
            Button("Stop Syncing", role: .destructive) { remove(folder) }
            Button("Cancel", role: .cancel) {}
        } message: { folder in
            let encrypted = names(Array(folder.encryptedFor))
            let consequence = Text("No files are deleted. Everything stays on \(places(folder)), but changes are no longer copied to or from this Mac.")
            if encrypted.isEmpty { consequence }
            else { Text("\(consequence)\n\nThe encrypted copy on \(encrypted.formatted(.list(type: .and))) stays, too. Nobody can read it without this folder’s password.") }
        }
    }

    /// Where the files can still be found and read afterwards.
    private func places(_ folder: Folder) -> String {
        ([String(localized: "this Mac")] + names(folder.sharedWith.filter { !folder.encryptedFor.contains($0) })).formatted(.list(type: .and))
    }

    private func names(_ servers: [DeviceID]) -> [String] { servers.compactMap { model.snapshot.server($0)?.name } }

    private func remove(_ folder: Folder, copyingPassword: Bool = false) {
        Task {
            if copyingPassword { guard await model.copyPasswords(of: [folder]) else { return } }
            let isGone = await model.perform(.folder(folder.id), failureTitle: "Couldn’t remove “\(folder.name)”") { try await $0.removeFolder(folder.id) }
            if isGone { navigator.close(.folder(folder.id)) }
        }
    }
}
