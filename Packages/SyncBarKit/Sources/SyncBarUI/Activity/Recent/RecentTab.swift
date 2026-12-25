import SwiftUI
import SyncCore

/// What has been synced, newest first. Works while Syncthing is stopped too: the past doesn't change.
struct RecentTab: View {
    @Binding var filter: ActivityFilter
    @Binding var tab: ActivityTab

    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router
    /// Grouped once per change. The snapshot is replaced every second while something is syncing, and going
    /// through thousands of rows each time would be a waste.
    @State private var days: [ActivityDay] = []

    var body: some View {
        Group {
            if model.snapshot.activity.isEmpty {
                empty
            } else if days.isEmpty, filter.isActive {
                NothingFound(filter: $filter)
            } else {
                RecentList(days: days, thisDevice: model.snapshot.thisDevice?.name, tab: $tab)
            }
        }
        .onChange(of: model.snapshot.activity, initial: true) { group() }
        .onChange(of: filter) { group() }
        .task {
            // "Today" turns into "Yesterday" while the window stays open.
            for await _ in NotificationCenter.default.notifications(named: .NSCalendarDayChanged).map({ _ in }) { group() }
        }
    }

    @ViewBuilder private var empty: some View {
        let hasFolders = !model.snapshot.folders.isEmpty
        Placeholder {
            ContentUnavailableView {
                Label("No Activity Yet", systemImage: "clock.arrow.trianglehead.2.counterclockwise.rotate.90")
            } description: {
                hasFolders ? Text("Files show up here as they are synced.") : Text("Choose a folder, and its files show up here as they are synced.")
            } actions: {
                if !hasFolders, model.snapshot.engine.isRunning {
                    Button("Choose a Folder…") { model.settings.hasFinishedSetup ? router.openSettings(.folders, .addFolder(path: nil)) : router.openSetup(.folder) }
                }
            }
        }
    }

    private func group() { days = ActivityDay.grouping(model.snapshot.activity, by: filter) }
}

/// The rows themselves. A view of its own that doesn't look at the snapshot, so it is only gone through when
/// there is something new in it.
private struct RecentList: View {
    var days: [ActivityDay]
    var thisDevice: String?
    @Binding var tab: ActivityTab

    @Environment(AppModel.self) private var model
    @State private var selection: Set<ActivityItem.ID> = []

    var body: some View {
        List(selection: $selection) {
            ForEach(days) { day in
                Section {
                    GroupTitle { Text(day.title()) }
                    ForEach(day.items) { ActivityRow(item: $0, thisDevice: thisDevice) }
                }
            }
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: ActivityItem.ID.self) { ids in
            let items = items(ids)
            FileActions(files: items.map(\.file))
            if items.contains(where: { $0.kind == .conflict }) { Button("Show Conflicts", systemImage: "arrow.triangle.branch") { tab = .conflicts } }
            if items.contains(where: { $0.kind == .failed }) { Button("Show Failed Items", systemImage: "xmark.octagon") { tab = .failed } }
        } primaryAction: { ids in
            Finder.reveal(items(ids).compactMap { model.snapshot.url(of: $0.file) })
        }
    }

    private func items(_ ids: Set<ActivityItem.ID>) -> [ActivityItem] { days.flatMap(\.items).filter { ids.contains($0.id) } }
}

extension ActivityItem {
    fileprivate var file: FileReference { FileReference(folderID: folderID, path: path, isMissing: kind == .deleted) }
}
