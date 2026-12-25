import SwiftUI
import SyncCore
import SyncthingKit

/// What can be done with a server, for its context menu and the toolbar of its page.
struct ServerCommands: View {
    var server: Server
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            Button("Reconnect", systemImage: "arrow.clockwise") {
                Task { await model.perform(.server(server.id), failureTitle: "Couldn’t reconnect") { [id = server.id] in try await $0.reconnect(id) } }
            }
            .help("Drop the connection and try again")
            .disabled(server.isPaused)
            Button(server.isPaused ? "Resume" : "Pause", systemImage: server.isPaused ? "play" : "pause", action: togglePause)
                .help(server.isPaused ? "Resume syncing with this server" : "Pause syncing with this server")
        }
        .disabled(!model.canEditSyncing || model.snapshot.pause != nil || model.isRunning(.server(server.id)) || model.isRunning(.removal(of: server.id)))
    }

    private func togglePause() {
        let (id, pause) = (server.id, !server.isPaused)
        Task {
            await model.perform(.server(id), failureTitle: pause ? "Couldn’t pause “\(server.name)”" : "Couldn’t resume “\(server.name)”") { try await $0.setServer(id, paused: pause) }
        }
    }
}

extension View {
    /// Asks before a server is removed, and says what happens to the files.
    func serverRemoval(_ server: Binding<Server?>) -> some View { modifier(ServerRemoval(server: server)) }
}

private struct ServerRemoval: ViewModifier {
    @Binding var server: Server?
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigator.self) private var navigator
    /// Asked once it is known what can be offered, and unchanged while the answer is awaited.
    @State private var question: Question?

    private struct Question {
        var server: Server
        /// Folders the server has an encrypted copy of.
        var encrypted: [Folder]
        /// SyncBar can log in there and take back what it installed.
        var canUninstall: Bool
        /// Other servers have some of its folders, and may sync them with it directly.
        var hasNeighbors: Bool
        var isPlural: Bool { encrypted.count > 1 }
    }

    func body(content: Content) -> some View {
        content
            .task(id: server?.id) { await prepare() }
            .confirmationDialog("Remove “\(question?.server.name ?? "")”?", isPresented: Binding { question != nil } set: { if !$0 { (question, server) = (nil, nil) } }, presenting: question) { question in
                if question.encrypted.isEmpty {
                    Button("Remove Server", role: .destructive) { remove(question) }
                    if question.canUninstall { Button("Remove and Uninstall There", role: .destructive) { remove(question, uninstalling: true) } }
                } else {
                    Button(question.isPlural ? "Copy Passwords and Remove" : "Copy Password and Remove") { remove(question, copyingPasswords: true) }
                    if question.canUninstall {
                        Button(question.isPlural ? "Copy Passwords and Uninstall There" : "Copy Password and Uninstall There") { remove(question, copyingPasswords: true, uninstalling: true) }
                    }
                    Button("Remove Server", role: .destructive) { remove(question) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text(message($0)) }
    }

    private func prepare() async {
        guard let server else { return }
        let target = await model.service.sshTarget(for: server.id)
        let folders = model.snapshot.folders.filter { $0.sharedWith.contains(server.id) }
        question = Question(server: server, encrypted: folders.filter { $0.encryptedFor.contains(server.id) }, canUninstall: target != nil, hasNeighbors: folders.contains { $0.sharedWith.count > 1 })
    }

    private func message(_ question: Question) -> String {
        let name = question.server.name
        var paragraphs = [question.hasNeighbors
            ? String(localized: "This Mac stops syncing with \(name), and so do other servers that SyncBar has connected with it. No files are deleted anywhere.")
            : String(localized: "This Mac stops syncing with \(name). No files are deleted on either side.")]
        if !question.encrypted.isEmpty {
            let folders = question.encrypted.map(\.name).summary()
            paragraphs.append(question.isPlural
                ? String(localized: "It keeps its encrypted copies of \(folders), which nobody can read without the passwords.")
                : String(localized: "It keeps its encrypted copy of \(folders), which nobody can read without the password."))
        }
        if question.canUninstall {
            paragraphs.append(String(localized: "Uninstalling also logs in to \(name) and removes the Syncthing that SyncBar set up, unless other Macs use it too."))
        }
        return paragraphs.joined(separator: "\n\n")
    }

    private func remove(_ question: Question, copyingPasswords: Bool = false, uninstalling: Bool = false) {
        let (id, name) = (question.server.id, question.server.name)
        Task {
            if copyingPasswords { guard await model.copyPasswords(of: question.encrypted) else { return } }
            let isGone = await model.perform(.removal(of: id), failureTitle: "Couldn’t remove “\(name)”") { service in
                do {
                    try await service.removeServer(id, undoingSetUp: uninstalling)
                } catch where uninstalling && !(error is CancellationError || error is PartialSuccess) {
                    throw UninstallFailure(reason: error.localizedDescription)
                }
            }
            if isGone { navigator.close(.server(id)) }
        }
    }
}

/// A server that is gone for good can't be cleaned up, so this points out the way that still works.
private struct UninstallFailure: LocalizedError {
    var reason: String
    var errorDescription: String? { reason + "\n\n" + String(localized: "To remove the server without uninstalling anything there, choose Remove Server.") }
}

extension AppModel.Activity {
    /// Takes a while if Syncthing is uninstalled on the server first, so it is told apart from quick changes.
    static func removal(of id: DeviceID) -> Self { .other("remove-\(id.rawValue)") }
}
