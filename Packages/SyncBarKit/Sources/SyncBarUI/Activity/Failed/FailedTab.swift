import SwiftUI
import SyncCore

/// Items that can't be synced, by folder, with the reason and what to do about it. Folders that have stopped
/// altogether come first: nothing in them is being synced.
struct FailedTab: View {
    var list: LoadedList<FailedItem>
    @Binding var filter: ActivityFilter

    @Environment(AppModel.self) private var model
    @State private var selection: Set<FailedItem.ID> = []
    @State private var failure: InlineFailure?

    private struct Group: Identifiable {
        var id: String
        var name: String
        var items: [FailedItem]
    }

    var body: some View {
        let stopped = stoppedFolders, groups = groups
        SwiftUI.Group {
            if !model.snapshot.engine.isRunning {
                StatusPlaceholder()
            } else if stopped.isEmpty, groups.isEmpty {
                placeholder
            } else {
                rows(stopped, groups)
            }
        }
        .taskWhileVisible { await list.follow(model, every: .seconds(2), key: FailedKey.init) { try await $0.failedItems(nil) } }
        .failureAlert($failure)
    }

    @ViewBuilder private var placeholder: some View {
        switch list.phase {
        case .loading: LoadingPlaceholder()
        case .failed(let failure): FailurePlaceholder(failure: failure) { list.reload() }
        case .ready where filter.isActive && !list.items.isEmpty: NothingFound(filter: $filter)
        case .ready:
            Placeholder { ContentUnavailableView("Nothing Failed", systemImage: "checkmark.circle", description: Text("Items that can’t be synced show up here, with the reason.")) }
        }
    }

    private func rows(_ stopped: [Problem], _ groups: [Group]) -> some View {
        List(selection: $selection) {
            if !stopped.isEmpty {
                Section { ForEach(stopped) { StoppedFolderRow(problem: $0).selectionDisabled().listRowSeparator(.hidden) } }
            }
            ForEach(groups) { group in
                Section {
                    title(group)
                    ForEach(group.items) { FailedRow(item: $0) }
                    ForEach(FailedItem.Cause.all(in: group.items)) { FailureAdviceRow(cause: $0).selectionDisabled() }
                }
            }
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: FailedItem.ID.self) { ids in
            let items = list.items.filter { ids.contains($0.id) }
            FileActions(files: items.map(\.file))
        } primaryAction: { ids in
            Finder.reveal(list.items.filter { ids.contains($0.id) }.compactMap { model.snapshot.url(of: $0.file) })
        }
    }

    private func title(_ group: Group) -> some View {
        GroupTitle {
            Text("\(group.name)  \(Text(group.items.count == 1 ? "1 item" : "\(group.items.count) items").fontWeight(.regular))")
        } accessory: {
            if model.isRunning(.folder(group.id)) { ProgressView().controlSize(.mini) }
            Button("Try Again") { Task { await retry(group.id) } }
                .controlSize(.small)
                .disabled(model.isRunning(.folder(group.id)))
                .help("Look at the folder again and sync what can be synced")
        }
    }

    private var stoppedFolders: [Problem] {
        model.snapshot.problems.filter {
            guard case .folderFailed(let id, let name, _, _) = $0 else { return false }
            return filter.matches(folderID: id, path: name)
        }
    }

    private var groups: [Group] {
        let matching = Dictionary(grouping: list.items.filter { filter.matches(folderID: $0.folderID, path: $0.path) }, by: \.folderID)
        return model.snapshot.folders.compactMap { folder in matching[folder.id].map { Group(id: folder.id, name: folder.name, items: $0) } }
    }

    private func retry(_ folder: String) async {
        if case .failed(let reason) = await model.attempt(.folder(folder), failureTitle: "Couldn’t check for changes", { try await $0.rescan(folderID: folder) }) { failure = reason }
        list.reload()
    }
}

/// What can change the list: a different number of failures, or another look at a folder.
private nonisolated struct FailedKey: Equatable {
    var counts: [Int]
    var scans: [Date?]

    init(_ snapshot: SyncSnapshot) {
        counts = snapshot.folders.map(\.failedItems)
        scans = snapshot.folders.map { $0.failedItems > 0 ? $0.lastScan : nil }
    }
}

extension FailedItem {
    fileprivate var file: FileReference { FileReference(folderID: folderID, path: path) }
}
