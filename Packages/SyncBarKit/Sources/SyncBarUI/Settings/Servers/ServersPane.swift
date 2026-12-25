import SwiftUI
import SyncCore

struct ServersPane: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigator.self) private var navigator
    @Environment(WindowRouter.self) private var router
    @State private var removing: Server?

    var body: some View {
        PaneForm {
            StatusNotice()
            ConnectionRequests()
            Section {
                if model.snapshot.servers.isEmpty {
                    NoServers()
                } else {
                    ForEach(model.snapshot.servers) { server in
                        PageRow { navigator.open(.server(server.id)) } content: { ServerRow(server: server) }
                            .contextMenu {
                                ServerCommands(server: server)
                                Divider()
                                Button("Remove…", systemImage: "trash", role: .destructive) { removing = server }
                                    .disabled(!model.canEditSyncing || model.isRunning(.removal(of: server.id)))
                            }
                    }
                }
            }
            BetweenServersSection()
            ThisMacSection()
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Add Server…", systemImage: "plus") { router.openSetup(.server) }
                    .keyboardShortcut("n")
                    .help("Add a server")
                    .disabled(!model.canEditSyncing)
            }
        }
        .serverRemoval($removing)
    }
}

private struct NoServers: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router

    var body: some View {
        VStack(spacing: 10) {
            IconTile(symbol: "server.rack", tint: Palette.server, size: 40)
            VStack(spacing: 2) {
                Text("No Servers Yet").font(.headline)
                Text("Connect a server of yours over SSH, or with its device ID.").font(.subheadline).foregroundStyle(.secondary)
            }
            Button("Add Server…") { router.openSetup(.server) }.buttonStyle(.borderedProminent).disabled(!model.canEditSyncing)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
    }
}

private struct ServerRow: View {
    var server: Server
    @Environment(AppModel.self) private var model

    var body: some View {
        let link = ConnectionSummary(server, in: model.snapshot)
        HStack(spacing: 10) {
            IconTile(symbol: "server.rack", tint: Palette.server, size: 30).opacity(server.isPaused ? 0.5 : 1)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(verbatim: server.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    if server.isUntrusted { EncryptedMark() }
                }
                if let detail = link.detail { Text(verbatim: detail).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 12)
            ServerStatusLabel(server: server)
        }
        .font(.subheadline)
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// How the connection is, or that the server is on its way out.
struct ServerStatusLabel: View {
    var server: Server
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.isRunning(.removal(of: server.id)) {
            StatusLabel(text: "Removing…", tone: .active)
        } else {
            let link = ConnectionSummary(server, in: model.snapshot)
            StatusLabel(text: link.text, tone: link.tone)
        }
    }
}

/// Devices that tried to connect and aren't known here.
private struct ConnectionRequests: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let requests = model.snapshot.requests.filter { !$0.isFolder }
        if !requests.isEmpty {
            Section("Wants to connect") {
                ForEach(requests) { request in
                    if case .device(let id, let name, let address) = request {
                        NoticeRow(look: .symbol("questionmark.circle.fill", .active), title: Text(verbatim: name.isEmpty ? id.short : name),
                                  message: Text("From \(address). Its device ID starts with \(id.short). Only accept a device you know.")) {
                            HStack(spacing: 8) {
                                Button("Accept") { respond(to: request, "Couldn’t accept the device") { try await $0.accept(request, path: nil) } }
                                Button("Dismiss") { respond(to: request, "Couldn’t dismiss the request") { try await $0.dismiss(request) } }
                            }
                            .disabled(model.isRunning(.request(request.id)))
                        }
                    }
                }
            }
        }
    }

    private func respond(to request: IncomingRequest, _ failureTitle: String, _ action: @escaping @Sendable (any SyncService) async throws -> Void) {
        Task { await model.perform(.request(request.id), failureTitle: failureTitle, action) }
    }
}

private struct ThisMacSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            if let device = model.snapshot.thisDevice {
                LabeledContent("Name", value: device.name)
                LabeledContent("Device ID") { DeviceIDView(id: device.id) }
            } else {
                Text("This Mac gets a name and a device ID when Syncthing first runs.").foregroundStyle(.secondary)
            }
        } header: {
            Text("This Mac")
        } footer: {
            if model.snapshot.thisDevice != nil { Text("A server only accepts this Mac once it knows its device ID. The ID isn’t secret.") }
        }
    }
}
