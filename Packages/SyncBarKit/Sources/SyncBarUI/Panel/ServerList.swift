import AppKit
import SwiftUI
import SyncCore

struct ServerList: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router

    var body: some View {
        let servers = model.snapshot.servers
        PanelSection(title: servers.count == 1 ? "Server" : "Servers") {
            ForEach(servers) { ServerPanelRow(server: $0) }
        } accessory: {
            IconButton("Add a Server…", systemImage: "plus") { router.openSetup(.server) }
        }
    }
}

private struct ServerPanelRow: View {
    var server: Server
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router
    @Environment(PanelPresentation.self) private var presentation: PanelPresentation?
    @State private var report: HealthReport?

    private var shownReport: HealthReport { report ?? presentation?.healthReports[server.id] ?? HealthReport() }

    var body: some View {
        let connection = ConnectionSummary(server, in: model.snapshot)
        PanelRow(label: server.name, value: spokenState(connection), action: { router.openSettings(.servers, .server(server.id)) }) { isActive in
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    StatusEmblem(look: look, size: 24).frame(width: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(verbatim: server.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            if server.isUntrusted {
                                EncryptedMark()
                            }
                        }
                        Text(verbatim: subtitle(connection)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    if isActive { controls } else { trailing }
                }
                if server.hasLogin { health.padding(.leading, 36).padding(.top, 3) }
            }
            .task(id: isWatching) { if isWatching { await watch() } }
        } actions: {
            ServerMenu(server: server)
        }
        .help(tooltip)
    }

    // MARK: How busy it is

    @ViewBuilder private var health: some View {
        let report = shownReport
        Group {
            if report.failure == nil { HealthLine(health: report.health) } else { Text("CPU and memory couldn’t be read") }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        // From the last time the panel was open. New numbers take a moment.
        .opacity(report.health == nil || report.isRecent ? 1 : 0.5)
    }

    /// Nobody looks at a closed panel. Whether Syncthing is connected doesn't matter: this goes over SSH, which may well
    /// answer when Syncthing doesn't.
    private var isWatching: Bool { server.hasLogin && presentation?.isShown != false }

    /// Follows the server for as long as the panel is open, and tries again now and then if it doesn't answer.
    private func watch() async {
        while !Task.isCancelled, let readings = await model.service.health(of: server.id) {
            var hasAnswered = false
            do {
                for try await health in readings {
                    record { $0.note(health) }
                    hasAnswered = true
                }
            } catch {
                guard !Task.isCancelled else { return }
                // A connection that broke off, as when the Mac wakes up, can usually be made again at once.
                if !hasAnswered { record { $0.note(error) } }
            }
            try? await Task.sleep(for: .seconds(hasAnswered ? 1 : 15))
        }
    }

    private func record(_ update: (inout HealthReport) -> Void) {
        var next = shownReport
        update(&next)
        report = next
        presentation?.healthReports[server.id] = next
    }

    // MARK: Words

    /// The app's mark in small: this Mac on the left, this server on the right.
    private var look: StatusEmblem.Look {
        guard model.snapshot.engine.isRunning else { return .off }
        return switch server.link {
        case .connected: server.pendingItems > 0 && model.snapshot.status == .syncing ? .working(server.completion) : .inSync
        case .connecting: .working(nil)
        case .paused: .paused
        case .offline: .serverMissing
        }
    }

    private func subtitle(_ connection: ConnectionSummary) -> String {
        if case .offline = server.link, let detail = connection.detail { return "\(connection.text), \(detail.prefix(1).lowercased() + detail.dropFirst())" }
        return connection.text
    }

    private func spokenState(_ connection: ConnectionSummary) -> String {
        var parts = [subtitle(connection)]
        if server.isUntrusted { parts.append("only stores encrypted copies") }
        if isBusy {
            parts.append("download \(Format.rate(server.downloadRate, inBits: model.settings.showsSpeedInBits))")
            parts.append("upload \(Format.rate(server.uploadRate, inBits: model.settings.showsSpeedInBits))")
        } else if let waiting {
            parts.append(waiting)
        }
        if let health = shownReport.health { parts.append(health.spoken) }
        return parts.joined(separator: ", ")
    }

    /// Where a server isn't enough to explain, the row is short on words and this isn't.
    private var tooltip: String {
        guard model.snapshot.engine.phase == .running else { return "" }
        var lines = switch server.link {
        case .connected(let connection):
            ["\(connection.protocolName) \(connection.address)\(server.clientVersion.map { ", Syncthing \(versionNumber($0))" } ?? "")"]
        case .offline(let reason): [reason.explanation(server: server.name)]
        case .connecting, .paused: [String]()
        }
        if let failure = shownReport.failure { lines.append(failure) }
        if server.isConnected, !server.hasLogin { lines.append(String(localized: "To see its CPU and memory here, enter an SSH login in its settings.")) }
        return lines.joined(separator: "\n")
    }

    private var isBusy: Bool { server.isConnected && server.uploadRate + server.downloadRate > 2_000 }
    private var waiting: String? {
        guard server.pendingItems > 0 else { return nil }
        return server.pendingBytes >= 100_000 ? "\(Format.bytes(server.pendingBytes)) waiting" : server.pendingItems == 1 ? "1 item waiting" : "\(server.pendingItems.formatted()) items waiting"
    }

    @ViewBuilder private var trailing: some View {
        if isBusy {
            HStack(spacing: 8) {
                if server.downloadRate > 2_000 { Speed(direction: .incoming, value: server.downloadRate) }
                if server.uploadRate > 2_000 { Speed(direction: .outgoing, value: server.uploadRate) }
            }
            .font(.caption)
        } else if let waiting {
            Text(verbatim: waiting).font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private var controls: some View {
        HStack(spacing: 2) {
            if case .offline = server.link { IconButton("Try to Reconnect", systemImage: "arrow.clockwise") { reconnect() } }
            if model.snapshot.pause == nil, model.snapshot.servers.count > 1 {
                IconButton(server.isPaused ? "Resume This Server" : "Pause This Server", systemImage: server.isPaused ? "play.fill" : "pause.fill") { setPaused(!server.isPaused) }
            }
        }
        .disabled(model.isRunning(.server(server.id)) || !model.snapshot.engine.isRunning)
    }

    private func reconnect() { Task { await model.perform(.server(server.id), failureTitle: "Couldn’t reconnect") { [id = server.id] in try await $0.reconnect(id) } } }
    private func setPaused(_ paused: Bool) {
        Task { await model.perform(.server(server.id), failureTitle: paused ? "Couldn’t pause the server" : "Couldn’t resume the server") { [id = server.id] in try await $0.setServer(id, paused: paused) } }
    }
}

struct ServerMenu: View {
    var server: Server
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router

    var body: some View {
        let id = server.id
        Group {
            // A pause is for all servers, and ends for all of them.
            if server.isPaused {
                Button("Resume This Server") { Task { await model.perform(.server(id), failureTitle: "Couldn’t resume the server") { try await $0.setServer(id, paused: false) } } }
            } else {
                Button("Pause This Server") { Task { await model.perform(.server(id), failureTitle: "Couldn’t pause the server") { try await $0.setServer(id, paused: true) } } }
                Button("Reconnect") { Task { await model.perform(.server(id), failureTitle: "Couldn’t reconnect") { try await $0.reconnect(id) } } }
            }
        }
        .disabled(!model.snapshot.engine.isRunning || model.snapshot.pause != nil)
        Divider()
        Button("Copy Device ID") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(id.rawValue, forType: .string)
        }
        Button("Server Settings…") { router.openSettings(.servers, .server(id)) }
    }
}
