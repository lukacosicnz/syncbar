import SwiftUI
import SyncCore

/// The chosen folder and how to sync it.
struct FolderFields: View {
    @Bindable var choice: FolderChoice
    var path: String
    /// All servers there are, to choose from.
    var servers: [Server]
    /// The folder on the server that new ones go into, if this window set the server up.
    var serverDirectory: String?
    var onChange: () -> Void

    var body: some View {
        if let failure = choice.failure { LabeledContent("") { Notice(failure) } }
        LabeledContent("On this Mac") {
            HStack(spacing: 6) {
                FileIcon(name: path, isDirectory: true)
                Text((path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle).help(path)
                Button("Change…", action: onChange).controlSize(.small)
            }
        }
        ForEach(choice.findings) { finding in
            LabeledContent("") { Notice(kind: Notice.Kind(finding.severity), title: finding.title, message: finding.message) }
        }
        if let offer = choice.offer {
            LabeledContent("From") {
                HStack(spacing: 8) {
                    Text(offer.serverName)
                    if offer.isEncrypted { EncryptedLabel() }
                }
            }
            if offer.isEncrypted {
                SecureField("Password", text: $choice.password, prompt: Text("The one you kept for this folder"))
                FieldNote(Text("\(offer.serverName) can’t read this folder. The password turns it back into your files, here on this Mac."))
            } else {
                options
            }
        } else {
            destination
            options
        }
    }

    @ViewBuilder private var destination: some View {
        if servers.count > 1 {
            LabeledContent("On") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(servers) { server in
                        Toggle(isOn: Binding { !choice.excludedServers.contains(server.id) } set: { isOn in
                            if isOn { choice.excludedServers.remove(server.id) } else { choice.excludedServers.insert(server.id) }
                        }) {
                            HStack(spacing: 8) {
                                Text(server.name)
                                if server.isUntrusted { EncryptedLabel() }
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
            }
        } else if let server = servers.first {
            LabeledContent("On \(server.name)") {
                HStack(spacing: 8) {
                    if let serverDirectory { Text("\(serverDirectory)/\(choice.name.isEmpty ? "…" : choice.name)").lineLimit(1).truncationMode(.middle) }
                    else { Text("Where its Syncthing keeps new folders").foregroundStyle(.secondary) }
                    if server.isUntrusted { EncryptedLabel() }
                }
            }
        }
    }

    @ViewBuilder private var options: some View {
        TextField("Name", text: $choice.name, prompt: Text("Name"))
        Picker("Direction", selection: $choice.direction) {
            ForEach([Folder.Direction.both, .sendOnly, .receiveOnly], id: \.self) { direction in
                Label(direction.title, systemImage: direction.setupSymbol).tag(direction)
            }
        }
        .fixedSize()
        FieldNote(Text(choice.direction.setupExplanation))
        LabeledContent("Leave out") {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(IgnorePreset.allCases) { preset in
                    Toggle(isOn: Binding { choice.presets.contains(preset) } set: { isOn in
                        if isOn { choice.presets.insert(preset) } else { choice.presets.remove(preset) }
                    }) {
                        Text(preset.title)
                        Text(preset.explanation)
                    }
                    .toggleStyle(.checkbox)
                }
            }
        }
    }
}

extension Notice.Kind {
    init(_ severity: FolderPathCheck.Finding.Severity) {
        self = switch severity {
        case .blocking: .failure
        case .warning: .warning
        case .note: .note
        }
    }
}

extension Folder.Direction {
    fileprivate var setupSymbol: String {
        switch self {
        case .both: "arrow.left.arrow.right"
        case .sendOnly: "arrow.right"
        case .receiveOnly, .receiveEncrypted: "arrow.left"
        }
    }
    fileprivate var setupExplanation: LocalizedStringKey {
        switch self {
        case .both: "Changes on either side reach the other."
        case .sendOnly: "The server gets this Mac’s files. Changes made there don’t come back."
        case .receiveOnly, .receiveEncrypted: "This Mac gets the server’s files. Changes made here stay here."
        }
    }
}
