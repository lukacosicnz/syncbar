import SwiftUI
import SyncCore

/// Root of the activity window: what was synced, what is still on its way, and what needs a decision.
public struct ActivityView: View {
    @Environment(AppModel.self) private var model
    private let requested: ActivityTab
    private let request: Int
    @State private var tab: ActivityTab
    @State private var filter: ActivityFilter
    @State private var isNarrow = false
    @State private var watchesConflicts: Bool
    @FocusState private var isSearching: Bool

    // Kept here rather than in the tabs, so that switching back and forth doesn't start from nothing.
    @State private var pending = LoadedList<PendingItem>()
    @State private var failed = LoadedList<FailedItem>()
    @State private var conflicts = LoadedList<ConflictedFile>()

    public init(tab: ActivityTab = .recent) { self.init(tab: tab, filter: ActivityFilter()) }

    /// - Parameters:
    ///   - filter: what to narrow the lists down to from the start.
    ///   - request: counts how often the window was asked for a tab, see `WindowRequest`.
    init(tab: ActivityTab, filter: ActivityFilter = ActivityFilter(), request: Int = 0) {
        requested = tab
        self.request = request
        _tab = State(initialValue: tab)
        _filter = State(initialValue: filter)
        _watchesConflicts = State(initialValue: tab == .conflicts)
    }

    public var body: some View {
        content
            .frame(minWidth: 600, maxWidth: .infinity, minHeight: 300, maxHeight: .infinity)
            // The color of a list, for tabs that have none at the moment.
            .background(Color(nsColor: .controlBackgroundColor), ignoresSafeAreaEdges: .all)
            .navigationTitle("Activity")
            .navigationSubtitle(filter.folderID.flatMap { model.snapshot.folder($0)?.name } ?? "")
            // The tabs and what is being typed need the room more than the name of the window does.
            .toolbar(removing: isNarrow || isSearching ? .title : nil)
            .onGeometryChange(for: Bool.self) { $0.size.width < 640 } action: { isNarrow = $0 }
            .searchable(text: $filter.search, placement: .toolbar, prompt: "Search")
            .searchFocused($isSearching)
            .toolbar {
                ToolbarItem(placement: .primaryAction) { ActivityTabPicker(tab: $tab, counts: counts) }
                // Without the title to push them there, the filter and the search field need help to stay on the right.
                ToolbarSpacer(isNarrow ? .flexible : .fixed, placement: .primaryAction)
                ToolbarItem(placement: .primaryAction) { FolderFilterMenu(folderID: $filter.folderID, folders: model.snapshot.folders) }
            }
            .background { ActivityShortcuts(tab: $tab) { isSearching = true } }
            // The window may be asked for a tab while it is open. Whoever does that wants to see everything in it.
            .onChange(of: request) {
                tab = requested
                filter = ActivityFilter()
            }
            .onChange(of: tab) {
                if tab == .conflicts { watchesConflicts = true }
            }
            .onChange(of: model.snapshot.folders.map(\.id)) { _, folders in
                if let id = filter.folderID, !folders.contains(id) { filter.folderID = nil }
            }
            .failureAlert()
            // Avoid scanning every folder index on launch unless the user visits Conflicts or activity shows one.
            .taskWhileVisible(when: shouldWatchConflicts) { await conflicts.follow(model, every: .seconds(5), key: ConflictsKey.init) { try await $0.conflicts() } }
    }

    private var shouldWatchConflicts: Bool {
        watchesConflicts || tab == .conflicts || model.snapshot.activity.contains { $0.kind == .conflict }
    }

    @ViewBuilder private var content: some View {
        switch tab {
        case .recent: RecentTab(filter: $filter, tab: $tab)
        case .remaining: RemainingTab(list: pending, filter: $filter)
        case .failed: FailedTab(list: failed, filter: $filter)
        case .conflicts: ConflictsTab(list: conflicts, filter: $filter)
        }
    }

    private var counts: [ActivityTab: Int] {
        let snapshot = model.snapshot
        let stopped = snapshot.problems.count { if case .folderFailed = $0 { true } else { false } }
        return [.remaining: snapshot.transfer.itemsRemaining, .failed: snapshot.folders.reduce(stopped) { $0 + $1.failedItems }, .conflicts: conflicts.items.count]
    }
}

/// What can turn up new conflicts or settle old ones.
private nonisolated struct ConflictsKey: Equatable {
    var isRunning: Bool
    var folders: [String]
    var seen: [String]

    init(_ snapshot: SyncSnapshot) {
        isRunning = snapshot.engine.isRunning
        folders = snapshot.folders.map(\.id)
        seen = snapshot.activity.compactMap { $0.kind == .conflict || ($0.kind == .deleted && ConflictName.isConflict($0.path)) ? $0.id : nil }
    }
}

/// ⌘1 to ⌘4 for the tabs and ⌘F for the search field. The app has no menu bar of its own to put them in.
private struct ActivityShortcuts: View {
    @Binding var tab: ActivityTab
    var search: () -> Void

    var body: some View {
        ZStack {
            ForEach(Array(ActivityTab.allCases.enumerated()), id: \.element) { index, item in
                Button("") { tab = item }.keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
            }
            Button("", action: search).keyboardShortcut("f")
        }
        .opacity(0)
        .accessibilityHidden(true)
    }
}
