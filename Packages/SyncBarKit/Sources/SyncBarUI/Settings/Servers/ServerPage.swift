import SwiftUI
import SyncCore
import SyncthingKit

/// Everything about one server.
struct ServerPage: View {
    var serverID: DeviceID

    @Environment(AppModel.self) private var model
    @State private var pending = PendingEdit<ServerDraft>()
    @State private var removing: Server?
    @State private var logins = 0

    var body: some View {
        if let server = model.snapshot.server(serverID) {
            let draft = draft(server)
            let isBeingRemoved = model.isRunning(.removal(of: serverID))
            PaneForm {
                StatusNotice()
                ServerOverview(server: server)
                Group {
                    Section {
                        CommitField("Name", value: server.name) { name in draft.change { $0.name = name } }
                    }
                    ServerFoldersSection(server: server, acceptsFolders: draft.binding(\.acceptsFoldersAutomatically), logins: logins)
                    ServerPrivacySection(server: server, draft: draft)
                    AddressSection(server: server, addresses: draft.binding(\.addresses))
                    Section {
                        SpeedLimitRow(title: "Limit download speed", limit: draft.binding(\.limits.download), suggestion: 4883)
                        SpeedLimitRow(title: "Limit upload speed", limit: draft.binding(\.limits.upload), suggestion: 977)
                    } header: {
                        Text("Speed")
                    } footer: {
                        Text("For this server only. The limits under Speed apply as well.")
                    }
                    ServerLoginSection(server: server, changes: $logins)
                    ServerAdvancedSection(server: server, compression: draft.binding(\.compression))
                    RemovalFooter(title: "Remove Server…", explanation: "No files are deleted on either side.", isRunning: isBeingRemoved) { removing = server }
                }
                .disabled(!model.canEditSyncing || isBeingRemoved)
            }
            .toolbar { ToolbarItemGroup(placement: .primaryAction) { ServerCommands(server: server) } }
            .serverRemoval($removing)
        } else {
            ContentUnavailableView("Server Not Found", systemImage: "questionmark", description: Text("It may have been removed in another window."))
        }
    }

    private func draft(_ server: Server) -> LiveDraft<ServerDraft> {
        LiveDraft(ServerDraft(server), pending: pending, current: { model.snapshot.server(serverID).map(ServerDraft.init) }) { draft in
            await model.perform(.server(serverID), failureTitle: "Couldn’t save the change") { try await $0.updateServer(draft) }
        }
    }
}

private struct ServerOverview: View {
    var server: Server
    @Environment(AppModel.self) private var model

    var body: some View {
        let link = ConnectionSummary(server, in: model.snapshot)
        Section {
            HStack(spacing: 12) {
                IconTile(symbol: "server.rack", tint: Palette.server, size: 44).opacity(server.isPaused ? 0.5 : 1)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(verbatim: server.name).font(.title2.weight(.semibold)).lineLimit(2)
                        if server.isUntrusted { EncryptedMark() }
                    }
                    ServerStatusLabel(server: server)
                    if let detail = link.detail { Text(verbatim: detail).font(.subheadline).foregroundStyle(.secondary) }
                }
            }
            .padding(.vertical, 4)

            if model.snapshot.engine.isRunning { problem }
            if case .connected(let connection) = server.link {
                LabeledContent("Address") { Text(verbatim: connection.address).monospacedDigit().textSelection(.enabled) }
                LabeledContent("Protocol", value: connection.protocolName)
                if server.downloadRate + server.uploadRate >= 1000 { LabeledContent("Speed now") { rates } }
            }
            // Only Syncthing knows, and only while it's running.
            if model.snapshot.engine.isRunning { LabeledContent("Waiting to be sent") { Text(verbatim: waiting).monospacedDigit() } }
            if let version = server.clientVersion { LabeledContent("Syncthing version", value: versionNumber(version)) }
        }
    }

    /// The problem brings its fixes along. Being offline isn't always a problem, but it always has a reason.
    @ViewBuilder private var problem: some View {
        let problems = model.snapshot.problems.filter { $0.serverID == server.id }
        if !problems.isEmpty {
            ForEach(problems) { ProblemRow(problem: $0, page: .server(server.id)) }
        } else if case .offline(let reason) = server.link {
            NoticeRow(look: .symbol("info.circle.fill", .neutral), title: Text("Not connected"), message: Text(reason.explanation(server: server.name)))
        }
    }

    private var rates: some View {
        HStack(spacing: 12) {
            rate("Download", server.downloadRate, "arrow.down")
            rate("Upload", server.uploadRate, "arrow.up")
        }
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    private func rate(_ name: String, _ bytesPerSecond: Double, _ symbol: String) -> some View {
        let rate = Format.rate(bytesPerSecond, inBits: model.settings.showsSpeedInBits)
        return Label(rate, systemImage: symbol).accessibilityLabel("\(name) \(rate)")
    }

    private var waiting: String {
        guard server.pendingItems > 0 || server.pendingBytes > 0 else { return "Nothing" }
        let items = server.pendingItems == 1 ? "1 item" : "\(server.pendingItems.formatted()) items"
        return "\(Format.bytes(server.pendingBytes)), \(items)"
    }
}

private struct ServerAdvancedSection: View {
    var server: Server
    @Binding var compression: String
    @State private var isExpanded = false

    var body: some View {
        Section("Advanced", isExpanded: $isExpanded) {
            Picker(selection: $compression) {
                Text("Everything").tag("always")
                Text("File lists only").tag("metadata")
                Text("Off").tag("never")
            } label: {
                Text("Compress")
                Text("What this Mac sends. Text and documents get much smaller. Photos, videos and archives don’t, so they’re sent as they are.")
            }
            if server.isIntroducer {
                LabeledContent("Introducer", value: String(localized: "Yes"))
            }
            LabeledContent("Device ID") { DeviceIDView(id: server.id) }
        }
    }
}
