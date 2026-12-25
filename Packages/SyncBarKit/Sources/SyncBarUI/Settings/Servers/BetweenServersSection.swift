import SwiftUI
import SyncCore
import SyncthingKit

/// Whether servers sync with each other as well. Those that do stay up to date while this Mac sleeps.
struct BetweenServersSection: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigator.self) private var navigator
    /// `nil` until the servers have been asked.
    @State private var links: [ServerLink]?
    /// Counts up to look again right after connecting two servers.
    @State private var attempt = 0

    private struct Occasion: Equatable {
        var pairs: [ServerPair]
        var hasSheet: Bool
        var attempt: Int
    }

    var body: some View {
        let pairs = ServerPair.all(in: model.snapshot)
        if !pairs.isEmpty, model.canEditSyncing {
            Section {
                ForEach(pairs) { pair in
                    ServerPairRow(pair: pair, link: links?.first { $0.id == pair.id }, isConnecting: model.isRunning(activity(pair))) { connect(pair) }
                }
            } header: {
                Text("Between servers").task(id: Occasion(pairs: pairs, hasSheet: navigator.sheet != nil, attempt: attempt)) { await follow() }
            } footer: {
                Text("Servers that are connected to each other keep each other up to date while this Mac sleeps.")
            }
        }
    }

    /// Goes on looking while something isn't connected: SyncBar connects the servers it can log in to by
    /// itself, a moment after a folder is shared with both.
    private func follow() async {
        while !Task.isCancelled {
            let found = await model.service.serverLinks()
            guard !Task.isCancelled else { return }
            links = found
            guard found.contains(where: \.mayChangeSoon) else { return }
            try? await Task.sleep(for: .seconds(15))
        }
    }

    private func connect(_ pair: ServerPair) {
        guard let link = links?.first(where: { $0.id == pair.id }) else { return }
        guard case .incomplete = link.state else { return navigator.present(.connectServers(link)) }
        Task {
            let isDone = await model.perform(activity(pair), failureTitle: "Couldn’t connect \(pair.first) and \(pair.second)") { try await $0.connectServers(link, targets: [:]) }
            if isDone { attempt += 1 }
        }
    }

    private func activity(_ pair: ServerPair) -> AppModel.Activity { .other("connect-\(pair.id)") }
}

extension ServerLink {
    fileprivate var mayChangeSoon: Bool {
        switch state {
        case .incomplete, .disconnected, .notApproved, .notShared: true
        case .connected, .unknown: false
        }
    }
}

/// Two servers that both sync the same folders with this Mac.
struct ServerPair: Identifiable, Equatable {
    var id: String
    var first: String
    var second: String
    var folders: [String]

    static func all(in snapshot: SyncSnapshot) -> [ServerPair] {
        snapshot.servers.enumerated().flatMap { index, first in
            snapshot.servers.dropFirst(index + 1).compactMap { second in
                let common = snapshot.folders.filter { $0.sharedWith.contains(first.id) && $0.sharedWith.contains(second.id) }
                guard !common.isEmpty else { return nil }
                return ServerPair(id: ServerLink(first.id, second.id, state: .unknown).id, first: first.name, second: second.name, folders: common.map(\.name))
            }
        }
    }
}

struct ServerPairRow: View {
    var pair: ServerPair
    /// `nil` while it isn't known yet.
    var link: ServerLink?
    var isConnecting = false
    var connect: () -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: pair.first)
                    Image(systemName: "arrow.left.and.right").imageScale(.small).foregroundStyle(.secondary).accessibilityLabel("and")
                    Text(verbatim: pair.second)
                }
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.middle)
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if isConnecting { ProgressView().controlSize(.small) }
            trailing.disabled(isConnecting)
        }
        .font(.subheadline)
        .padding(.vertical, 2)
    }

    private var detail: LocalizedStringKey {
        switch link?.state {
        case .incomplete(let folders): "Not connected. Changes to \(folders.summary()) go through this Mac."
        case .unknown: "To find out, SyncBar has to log in to one of them."
        case .notApproved(let owner): "Add \(name(link?.other(than: owner)))’s device ID to Syncthing on \(name(owner)) to connect them."
        case .notShared(let owner, let folders): "In Syncthing on \(name(owner)), share \(folders.summary()) with \(name(link?.other(than: owner)))."
        case .connected, .disconnected, nil: "\(pair.folders.summary())"
        }
    }

    private func name(_ server: DeviceID?) -> String { server.flatMap(model.snapshot.server)?.name ?? "" }

    @ViewBuilder private var trailing: some View {
        switch link?.state {
        case .connected: StatusLabel(text: "Connected", tone: .good)
        case .disconnected: StatusLabel(text: "Not connected right now", tone: .neutral)
        case .notApproved(let owner): if let other = link?.other(than: owner) { CopyButton(title: "Copy Device ID", text: other.rawValue).labelStyle(.titleOnly) }
        case .notShared: StatusLabel(text: "Not shared yet", tone: .neutral)
        case .incomplete: Button("Connect", action: connect)
        case .unknown: Button("Connect…", action: connect)
        case nil:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Checking…").foregroundStyle(.secondary)
            }
        }
    }
}
