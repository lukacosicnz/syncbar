import SwiftUI
import SyncCore

/// A choice between two versions, waiting to be confirmed. The words say which file moves where.
struct ConflictDecision: Identifiable {
    var files: [ConflictedFile]
    var choice: ConflictChoice
    /// Name of this Mac in Syncthing, to call it "this Mac" instead.
    var thisDevice: String?

    var id: String { files.map(\.id).joined() }
    private var name: String { files.first.map { ItemPath($0.path).name } ?? "" }

    var title: Text {
        switch choice {
        case .keepCurrent: files.count == 1 ? Text("Keep the current version of “\(name)”?") : Text("Keep the current versions of \(files.count) files?")
        case .useConflictCopy: Text("Use the other version of “\(name)”?")
        }
    }

    var message: Text {
        guard files.count == 1, let file = files.first else { return Text("The \(files.count) versions that were set aside go to the Trash.") }
        let origin = file.other.origin(thisDevice: thisDevice)
        switch choice {
        case .keepCurrent: return origin.map { Text("The version from \($0) goes to the Trash.") } ?? Text("The version that was set aside goes to the Trash.")
        case .useConflictCopy where file.current.changedAt == nil: return Text("The version that was set aside gets its original name back.")
        case .useConflictCopy: return origin.map { Text("The version from \($0) takes its place. The current one goes to the Trash.") } ?? Text("The version that was set aside takes its place. The current one goes to the Trash.")
        }
    }

    var button: LocalizedStringKey {
        switch choice {
        case .keepCurrent: files.count == 1 ? "Keep Current" : "Keep All Current"
        case .useConflictCopy: "Use the Other Version"
        }
    }
}

extension ConflictedFile {
    var currentFile: FileReference { FileReference(folderID: folderID, path: path) }
    var otherFile: FileReference { FileReference(folderID: folderID, path: conflictPath) }
    /// Whether both versions are on this Mac. Without the current one, the other is the last there is.
    var hasBoth: Bool { current.changedAt != nil && other.changedAt != nil }
}

extension ConflictedFile.Version {
    /// Whose version it is, in words.
    func origin(thisDevice: String?) -> String? { device == thisDevice && device != nil ? String(localized: "this Mac") : device }
}
