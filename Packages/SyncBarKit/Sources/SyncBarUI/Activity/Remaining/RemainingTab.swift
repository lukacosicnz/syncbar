import SwiftUI
import SyncCore
import SyncthingKit

/// What still has to be transferred: the files moving right now, then everything in line behind them.
struct RemainingTab: View {
    var list: LoadedList<PendingItem>
    @Binding var filter: ActivityFilter

    @Environment(AppModel.self) private var model
    @State private var selection: Set<String> = []

    /// More rows for one place than anyone reads. What lies beyond is given as a number.
    private static let limit = 500

    var body: some View {
        let snapshot = model.snapshot
        let transfers = snapshot.transfer.activeFiles.filter { filter.matches(folderID: $0.folderID, path: $0.path) }
        let groups = PendingGroup.all(in: snapshot, items: list.items, filter: filter)
        Group {
            if !snapshot.engine.isRunning || !hasWork(snapshot) {
                StatusPlaceholder()
            } else {
                rows(transfers, groups)
                    .overlay { if transfers.isEmpty, groups.isEmpty { filter.isActive ? AnyView(NothingFound(filter: $filter)) : AnyView(LoadingPlaceholder()) } }
                    .safeAreaBar(edge: .top, spacing: 0) { RemainingHeader() }
            }
        }
        .taskWhileVisible { await list.follow(model, every: .seconds(3), key: RemainingKey.init) { try await $0.pendingItems(limit: Self.limit) } }
    }

    private func hasWork(_ snapshot: SyncSnapshot) -> Bool {
        snapshot.transfer.isActive || snapshot.folders.contains { $0.neededItems + $0.neededDeletes + $0.outgoingItems > 0 } || snapshot.servers.contains { $0.pendingItems > 0 }
    }

    private func rows(_ transfers: [FileTransfer], _ groups: [PendingGroup]) -> some View {
        List(selection: $selection) {
            if !transfers.isEmpty {
                Section {
                    GroupTitle { Text("Now") }
                    ForEach(transfers) { TransferRow(file: $0, folder: name(of: $0.folderID)) }
                }
            }
            ForEach(groups) { group in
                Section {
                    PendingTitle(group: group)
                    if let server = group.server {
                        ForEach(standstills(on: server)) { StandstillRow(problem: $0, server: server, name: group.name).selectionDisabled() }
                    }
                    ForEach(group.items) { PendingRow(item: $0, folder: name(of: $0.folderID)) }
                    // Lines up with the names above it.
                    footnote(group).foregroundStyle(.secondary).padding(.leading, 26).selectionDisabled()
                }
            }
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: String.self) { FileActions(files: files($0, transfers, groups)) } primaryAction: { ids in
            Finder.reveal(files(ids, transfers, groups).compactMap { model.snapshot.url(of: $0) })
        }
    }

    @ViewBuilder private func footnote(_ group: PendingGroup) -> some View {
        if !filter.term.isEmpty {
            if list.items.count(where: { $0.destination == group.server }) >= Self.limit { Text("Only the first \(Self.limit) items were searched") }
        } else if case .failed(let failure) = list.phase, group.items.isEmpty {
            HStack {
                Text(failure.message)
                Button("Try Again") { list.reload() }.buttonStyle(.link)
            }
        } else if group.unlisted > 0, list.phase != .loading {
            // The title already says how many.
            group.items.isEmpty ? Text("Waiting for the list…") : Text("and \(group.unlisted) more")
        }
    }

    private func standstills(on server: DeviceID) -> [Problem] {
        model.snapshot.problems.filter { problem in
            guard case .itemsNotTaken(let folder, _, server, _, _, _, _) = problem else { return false }
            return filter.includes(folder)
        }
    }

    private func name(of folder: String) -> String { model.snapshot.folder(folder)?.name ?? folder }

    private func files(_ ids: Set<String>, _ transfers: [FileTransfer], _ groups: [PendingGroup]) -> [FileReference] {
        transfers.filter { ids.contains($0.id) }.map { FileReference(folderID: $0.folderID, path: $0.path, isMissing: true) }
            + groups.flatMap(\.items).filter { ids.contains($0.id) }.map { FileReference(folderID: $0.folderID, path: $0.path, isMissing: $0.destination == nil || $0.isDeletion) }
    }
}

/// The numbers that say that something in the list has been finished or added.
private nonisolated struct RemainingKey: Equatable {
    var incoming: [Int]
    var outgoing: [Int]

    init(_ snapshot: SyncSnapshot) {
        incoming = snapshot.folders.map { $0.neededItems + $0.neededDeletes }
        outgoing = snapshot.folders.map(\.outgoingItems) + snapshot.servers.map(\.pendingItems) + [snapshot.transfer.itemsRemaining]
    }
}
