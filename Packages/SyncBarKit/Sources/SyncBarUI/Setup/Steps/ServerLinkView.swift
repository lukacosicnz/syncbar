import SwiftUI
import SyncCore
import SyncthingKit

/// The server is in the configuration; this shows how the connection is coming along and what to do if it
/// isn't.
struct ServerLinkView: View {
    var id: DeviceID
    /// What to call it until it shows up in the snapshot.
    var name: String
    /// What the setup had to leave to the user.
    var warnings: [String]
    var model: AppModel

    private var server: Server? { model.snapshot.server(id) }
    private var title: String { server?.name ?? name }

    var body: some View {
        VStack(spacing: 18) {
            switch server?.link {
            case .connected(let connection):
                StepHeader(title: Text("\(title) is connected"), message: description(of: connection))
                Image(systemName: "checkmark.circle.fill").font(.system(size: 34)).foregroundStyle(Palette.good).accessibilityHidden(true)
            case .offline(.notAccepted):
                StepHeader(title: Text("Approve this Mac on \(title)"),
                           message: Text("The server answers, but it doesn’t know this Mac yet. Open Syncthing there, choose Add Remote Device and enter this ID."))
                if let mac = model.snapshot.thisDevice { ThisMacCard(device: mac) }
                waiting(Text("Connects by itself once it’s approved"))
            case .offline(let reason):
                StepHeader(title: Text("Can’t reach \(title) yet"), message: Text(reason.explanation(server: title)))
                actions(for: reason)
                waiting(Text("It keeps trying by itself"))
            case .paused:
                StepHeader(title: Text("\(title) is paused"), message: Text("It connects again as soon as syncing is resumed."))
            case .connecting, nil:
                StepHeader(title: Text("Connecting to \(title)…"), message: Text("The first time can take a minute. You can go on while it connects."))
                ProgressView().controlSize(.small)
            }
            ForEach(warnings, id: \.self) { Notice(kind: .warning, title: $0).frame(width: SetupMetrics.contentWidth) }
        }
    }

    private func description(of connection: Server.Connection) -> Text {
        switch (connection.transport, connection.isLocal) {
        case (.relay, _): Text("The connection goes through a relay, which is slower. Opening port 22000 (TCP and UDP) in the server’s firewall makes it direct.")
        case (_, true): Text("The connection is direct, over your own network.")
        case (_, false): Text("The connection is direct and encrypted.")
        }
    }

    private func waiting(_ text: Text) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            text.font(.callout).foregroundStyle(.secondary)
        }
    }

    private func actions(for reason: OfflineReason) -> some View {
        HStack(spacing: 8) {
            Button("Try Again") { Task { await model.perform(.server(id), failureTitle: "Couldn’t reconnect") { try await $0.reconnect(id) } } }
                .disabled(model.isRunning(.server(id)))
            if reason == .noRoute { Button("Open Privacy Settings…") { Links.open(Links.localNetwork) } }
        }
    }
}

/// This Mac's device ID to read, copy or scan.
private struct ThisMacCard: View {
    var device: ThisDevice

    var body: some View {
        Card(padding: 14) {
            HStack(spacing: 16) {
                QRCode(text: device.id.rawValue, size: 84)
                VStack(alignment: .leading, spacing: 8) {
                    Text("This Mac’s device ID").font(.headline)
                    DeviceIDText(id: device.id)
                    CopyButton(title: "Copy ID", text: device.id.rawValue)
                }
                Spacer(minLength: 0)
            }
        }
        .frame(width: SetupMetrics.contentWidth)
    }
}
