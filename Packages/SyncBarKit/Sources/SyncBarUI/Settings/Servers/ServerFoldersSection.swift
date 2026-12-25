import SwiftUI
import SyncCore
import SyncthingKit

/// What is synced with a server, where it is there, and what else it has.
struct ServerFoldersSection: View {
    var server: Server
    @Binding var acceptsFolders: Bool
    /// Changes when there's a new way to get there.
    var logins: Int
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigator.self) private var navigator
    /// What the server says about its folders. Only SyncBar's own way in leads to that, not Syncthing's connection.
    @State private var onServer: [ServerFolder] = []
    @State private var isLocked = false

    private struct Occasion: Equatable {
        var isReachable: Bool
        var folders: [String]
        var hasSheet: Bool
        var logins: Int
    }

    var body: some View {
        let folders = model.snapshot.folders.filter { $0.sharedWith.contains(server.id) }
        Section {
            ForEach(folders) { folder in
                PageRow { navigator.open(.folders, focus: .folder(folder.id)) } content: {
                    FileIcon(name: folder.name, isDirectory: true, size: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: folder.name).lineLimit(1).truncationMode(.middle)
                        if let there = onServer.first(where: { $0.id == folder.id }) { place(there) }
                    }
                    Spacer(minLength: 8)
                }
            }
            if folders.isEmpty { Text("No folder is synced with this server.").foregroundStyle(.secondary) }
            if !server.isUntrusted {
                ExplainedToggle("Accept new folders automatically",
                                "Folders that \(server.name) shares are added to this Mac without asking. Only for servers you control.",
                                isOn: $acceptsFolders)
            }
        } header: {
            Text("Folders").task(id: Occasion(isReachable: model.canEditSyncing && server.isConnected, folders: folders.map(\.id), hasSheet: navigator.sheet != nil, logins: logins)) {
                // A folder that was just shared needs a moment to appear there.
                for delay in [0.0, 6] where model.canEditSyncing {
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled else { return }
                    await look()
                    if folders.allSatisfy({ folder in onServer.contains { $0.id == folder.id } }) { return }
                }
            }
        }
        let others = onServer.filter { there in model.snapshot.folder(there.id) == nil }
        if !others.isEmpty || isLocked {
            Section("Only on \(server.name)") {
                ForEach(others) { folder in
                    LabeledContent {
                        Button("Add…") { navigator.present(.acceptFolder(folder.offer(from: server))) }.accessibilityLabel("Add \(folder.name)…")
                    } label: {
                        Text(verbatim: folder.name).lineLimit(1).truncationMode(.middle)
                        place(folder)
                    }
                }
                if isLocked {
                    LabeledContent {
                        Button("Log In…") { Task { await logIn() } }.disabled(model.isRunning(activity))
                    } label: {
                        Text("Folders this Mac doesn’t have")
                        Text("To see them, SyncBar has to log in to \(server.name).")
                    }
                }
            }
        }
    }

    private func place(_ folder: ServerFolder) -> some View {
        Text(verbatim: folder.path).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(folder.path)
    }

    private var activity: AppModel.Activity { .other("look-\(server.id)") }

    private func look() async {
        guard await model.service.sshTarget(for: server.id) != nil else {
            (onServer, isLocked) = ([], false)
            return
        }
        let found = try? await model.service.folders(on: server.id, mayAsk: false)
        guard !Task.isCancelled else { return }
        if let found { onServer = found }
        isLocked = found == nil && server.isConnected
    }

    private func logIn() async {
        await model.perform(activity, failureTitle: "Couldn’t look at the folders on \(server.name)") { [id = server.id] service in
            let found = try await service.folders(on: id, mayAsk: true)
            await MainActor.run {
                onServer = found
                isLocked = false
            }
        }
    }
}
