import SyncCore
import SyncthingKit

/// Everything still on its way to one place.
nonisolated struct PendingGroup: Identifiable, Equatable {
    /// `nil` for this Mac.
    var server: DeviceID?
    var name: String
    /// Those that have been loaded and match the filter.
    var items: [PendingItem]
    /// How many there really are and how much that is. `nil` when Syncthing's numbers don't fit the filter.
    var total: Int?
    var bytes: Int64?

    var id: String { server?.rawValue ?? "" }
    /// Items that exist but aren't in the list.
    var unlisted: Int { max(0, (total ?? 0) - items.count) }

    static func all(in snapshot: SyncSnapshot, items: [PendingItem], filter: ActivityFilter) -> [PendingGroup] {
        // Files that are being transferred right now have a place of their own.
        let active = Set(snapshot.transfer.activeFiles.map(\.id))
        let matching = items.filter { filter.matches(folderID: $0.folderID, path: $0.path) && !($0.destination == nil && active.contains($0.folderID + "\u{0}" + $0.path)) }
        let byDestination = Dictionary(grouping: matching, by: \.destination)
        let folders = snapshot.folders.filter { filter.includes($0.id) }
        let isSearch = !filter.term.isEmpty

        let mac = PendingGroup(name: "", items: byDestination[nil] ?? [],
                               total: isSearch ? nil : folders.reduce(0) { $0 + $1.neededItems + $1.neededDeletes } - snapshot.transfer.activeFiles.count { filter.includes($0.folderID) },
                               bytes: isSearch ? nil : folders.reduce(0) { $0 + $1.neededBytes })
        let servers = snapshot.servers.map { server in
            var group = PendingGroup(server: server.id, name: server.name, items: byDestination[server.id] ?? [])
            if isSearch { return group }
            if filter.folderID == nil {
                (group.total, group.bytes) = (server.pendingItems, server.pendingBytes)
            } else if let folder = folders.first, folder.sharedWith == [server.id] {
                // With several servers the folder only knows the sum.
                (group.total, group.bytes) = (folder.outgoingItems, folder.outgoingBytes)
            }
            return group
        }
        return ([mac] + servers).filter { !$0.items.isEmpty || ($0.total ?? 0) > 0 }
    }
}
