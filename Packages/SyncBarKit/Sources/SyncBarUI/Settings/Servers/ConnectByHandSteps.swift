import SwiftUI
import SyncCore

/// What to do in Syncthing's own web interface to make `host` sync with `peer`. Buttons and tabs are called what
/// they are called there.
struct ConnectByHandSteps: View {
    var host: Server
    var peer: Server
    @Environment(AppModel.self) private var model
    @State private var passwords: [String: String] = [:]

    var body: some View {
        let folders = model.snapshot.folders.filter { $0.sharedWith.contains(host.id) && $0.sharedWith.contains(peer.id) }
        let encrypts = peer.isUntrusted && !host.isUntrusted
        step(1, "Open Syncthing’s web interface on \(host.name) and click “Add Remote Device”. Enter this device ID:") {
            DeviceIDView(id: peer.id)
            Text("If \(peer.name) is already listed there, click “Edit” on it instead.").font(.subheadline).foregroundStyle(.secondary)
        }
        if encrypts {
            step(2, "Under “Advanced”, turn on “Untrusted”.")
            step(3, "Under “Sharing”, select these folders and enter the password next to each:") {
                ForEach(folders) { folder in
                    LabeledContent(folder.name) { if let password = passwords[folder.id] { PasswordValue(password: password) } }
                }
            }
            .task { await loadPasswords(folders) }
        } else {
            step(2, "Under “Sharing”, select \(folders.map(\.name).summary(limit: 6)).")
        }
        step(encrypts ? 4 : 3, "Click “Save”. If \(peer.name) then asks about \(host.name) or a folder in its own web interface, accept it.")
    }

    private func step(_ number: Int, _ text: LocalizedStringKey, @ViewBuilder content: () -> some View = { EmptyView() }) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: "\(number).").monospacedDigit().foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 8) {
                Text(text).fixedSize(horizontal: false, vertical: true)
                content()
            }
            Spacer(minLength: 0)
        }
    }

    private func loadPasswords(_ folders: [Folder]) async {
        for folder in folders { passwords[folder.id] = try? await model.service.encryptionPassword(folder.id) }
    }
}
