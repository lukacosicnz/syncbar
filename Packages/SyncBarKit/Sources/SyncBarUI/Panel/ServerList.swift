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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var report = HealthReport()
    @State private var showsReport = false
    @State private var lacksLogin = false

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
                // The row makes room for it as it appears, and what doesn't fit yet is cut off.
                health.padding(.leading, 36).padding(.top, 5)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(height: showsReport ? nil : 0, alignment: .top)
                    .clipped()
                    .opacity(showsReport ? 1 : 0)
            }
            .task(id: isActive && canLook) { await look(isActive && canLook) }
        } actions: {
            ServerMenu(server: server)
        }
        .help(tooltip)
    }

    // MARK: How busy it is

    @ViewBuilder private var health: some View {
        Group {
            if let health = report.health { HealthLine(health: health) } else if report.failure != nil { Text("CPU and memory couldn’t be read") }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    /// Nobody looks at a closed panel, and one that's offline won't answer.
    private var canLook: Bool {
        if case .offline = server.link { return false }
        return presentation?.isShown != false && model.snapshot.engine.isRunning
    }

    /// Follows the server for as long as the pointer rests on it.
    private func look(_ isWatching: Bool) async {
        guard isWatching else { return reveal(false) }
        // Passing by isn't resting.
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        let readings = await model.service.health(of: server.id)
        lacksLogin = readings == nil
        guard let readings, !Task.isCancelled else { return }
        if report.isRecent { reveal(true) }
        do {
            for try await health in readings {
                report.note(health)
                reveal(true)
            }
        } catch {
            guard !Task.isCancelled else { return }
            report.note(error)
            reveal(true)
        }
    }

    private func reveal(_ isShown: Bool) {
        guard isShown != showsReport else { return }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { showsReport = isShown }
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
        if showsReport, let health = report.health { parts.append(health.spoken) }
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
        if showsReport, let failure = report.failure { lines.append(failure) }
        if lacksLogin { lines.append(String(localized: "To see its CPU and memory here, enter an SSH login in its settings.")) }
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
