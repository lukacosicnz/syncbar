import SwiftUI
import SyncCore

/// The setup as shell commands, for people who would rather see and run them themselves.
struct ManualCommandsSheet: View {
    var pairing: ServerPairing
    var model: AppModel

    @Environment(\.dismiss) private var dismiss
    @State private var commands = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Set up the server yourself").font(.title2.bold())
                Text("Paste this into Terminal. It does the same as “Set Up Server” and ends with the server’s device ID. Enter that under “Already Runs Syncthing”.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if pairing.request == nil {
                Text("Replace “\(ServerPairing.placeholder)” in the first line with your user name and server.")
            }
            ScrollView([.vertical, .horizontal]) {
                Text(commands).font(.callout.monospaced()).textSelection(.enabled).fixedSize().padding(12)
            }
            // Otherwise the content is centered, and long scripts open in the middle.
            .defaultScrollAnchor(.topLeading)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.primary.opacity(0.055), in: .rect(cornerRadius: 10, style: .continuous))
            HStack {
                CopyButton(title: "Copy Commands", text: commands).disabled(commands.isEmpty)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560, height: 380)
        .task { if let request = pairing.commandsRequest { commands = await model.service.manualServerCommands(request) } }
    }
}
