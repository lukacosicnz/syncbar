import SwiftUI
import SyncCore
import SyncthingKit

/// Name, direction and the servers a folder is shared with.
struct FolderSharingSections: View {
    var folder: Folder
    var draft: LiveDraft<FolderDraft>
    var password: String?
    @Binding var ownPassword: String?
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router

    var body: some View {
        Section {
            CommitField("Name", value: folder.name) { name in draft.change { $0.label = name } }
        }
        Section("Direction") {
            if draft.value.direction == .receiveEncrypted {
                LabeledContent {} label: {
                    Text(Folder.Direction.receiveEncrypted.title)
                    Text(Folder.Direction.receiveEncrypted.explanation)
                }
            } else {
                DirectionPicker(direction: draft.binding(\.direction))
            }
        }
        Section {
            if model.snapshot.servers.isEmpty {
                LabeledContent("No servers yet") { Button("Add Server…") { router.openSetup(.server) } }
            } else {
                ServerToggles(selection: draft.binding(\.serverIDs), encrypted: folder.encryptedFor, canEncrypt: password != nil || NewPasswordRow.isAcceptable(ownPassword))
            }
            if let password {
                LabeledContent("Password") { PasswordValue(password: password) }
            } else if folder.encryptedFor.isEmpty, !untrusted.isEmpty {
                NewPasswordRow(password: $ownPassword, explanation: model.snapshot.reusesPassword
                    ? "The same one as for your other encrypted folders." : "SyncBar makes a strong one when you turn on \(untrusted.formatted(.list(type: .or))).")
            }
        } header: {
            Text("Sync with")
        } footer: {
            if password != nil {
                if folder.encryptedFor.isEmpty { Text("The password belongs to an encrypted copy made earlier. It’s used again if you make a new one.") }
                else { Text("Nobody can read the encrypted copy without the password, so keep it in a password manager. It can’t be changed later.") }
            }
        }
    }

    private var untrusted: [String] { model.snapshot.servers.filter(\.isUntrusted).map(\.name) }
}

/// The three directions with a line on each, so nobody has to try them out on real files.
struct DirectionPicker: View {
    @Binding var direction: Folder.Direction

    var body: some View {
        Picker("Direction", selection: $direction) {
            ForEach(Folder.Direction.choices, id: \.self) { choice in
                VStack(alignment: .leading, spacing: 1) {
                    Text(choice.title)
                    Text(choice.explanation).font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }
}

struct ServerToggles: View {
    @Binding var selection: Set<DeviceID>
    /// Servers that get an encrypted copy of this folder without being marked as untrusted, which only happens
    /// when it was set up in Syncthing itself.
    var encrypted: Set<DeviceID> = []
    /// Off while a password for the first encrypted copy is being typed.
    var canEncrypt = true
    @Environment(AppModel.self) private var model

    var body: some View {
        ForEach(model.snapshot.servers) { server in
            let link = ConnectionSummary(server, in: model.snapshot).text
            Toggle(isOn: contains(server.id)) {
                Text(verbatim: server.name)
                if server.isUntrusted || encrypted.contains(server.id) {
                    let detail = "Encrypted, \(link.prefix(1).lowercased() + link.dropFirst())"
                    Text("\(Image(systemName: "lock.fill")) \(detail)").accessibilityLabel(detail)
                } else {
                    Text(verbatim: link)
                }
            }
            .disabled(server.isUntrusted && !canEncrypt && !selection.contains(server.id))
        }
    }

    private func contains(_ id: DeviceID) -> Binding<Bool> {
        Binding { selection.contains(id) } set: { isOn in
            if isOn { selection.insert(id) } else { selection.remove(id) }
        }
    }
}
