import Foundation

/// A path inside a synced folder, taken apart for display.
nonisolated struct ItemPath: Equatable {
    var name: String
    /// The folders it is in, `site › src › legacy`; empty at the top level.
    var parents: String

    init(_ path: String) {
        let parts = path.split(separator: "/")
        name = parts.last.map(String.init) ?? path
        parents = parts.dropLast().joined(separator: " › ")
    }

    /// The same with the synced folder in front.
    func location(in folder: String) -> String { parents.isEmpty ? folder : "\(folder) › \(parents)" }
}

/// Syncthing marks the version it sets aside by adding date, time and device to the name.
nonisolated enum ConflictName {
    static func isConflict(_ path: String) -> Bool { path.contains(".sync-conflict-") }

    /// `Ideas.sync-conflict-20261225-101500-CLV65TA.md` was `Ideas.md`.
    static func original(_ path: String) -> String { path.replacing(/\.sync-conflict-\d{8}-\d{6}(-[A-Z2-7]{7})?/, with: "") }
}
