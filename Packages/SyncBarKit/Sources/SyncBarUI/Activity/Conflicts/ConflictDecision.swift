import SwiftUI
import SyncCore

/// The dialog describes the actual file operation, including the effect on other devices.
struct ConflictDecision: Identifiable {
    var files: [ConflictedFile]
    var choice: ConflictChoice

    var id: String { files.map(\.id).joined() }
    private var name: String { files.first.map { ItemPath($0.path).name } ?? "" }
    private var restores: Bool { choice == .useConflictCopy && files.first?.current.changedAt == nil }
    var destructive: Bool { choice != .keepBoth && !restores }

    var title: Text {
        switch choice {
        case .keepBoth: Text("Keep both versions of “\(name)”?")
        case .keepCurrent: files.count == 1 ? Text("Keep “\(name)” and trash the conflict copy?") : Text("Move \(files.count) conflict copies to the Trash?")
        case .useConflictCopy: restores ? Text("Restore “\(name)”?") : Text("Replace “\(name)” with the conflict copy?")
        }
    }

    var message: Text {
        guard let file = files.first else { return Text("") }
        switch choice {
        case .keepBoth:
            return Text("The current file stays in place. The copy becomes “\(file.savedCopyName)” in the same folder. The rename can sync to other devices. Neither file goes to the Trash.")
        case .keepCurrent where files.count > 1:
            return Text("The current files stay in place. These \(files.count) copies go to this Mac’s Trash. Their deletion can sync to other devices. Git data and incomplete pairs are excluded.")
        case .keepCurrent:
            return Text("“\(ItemPath(file.conflictPath).name)” goes to this Mac’s Trash. The current file stays in place. The deletion can sync to other devices.")
        case .useConflictCopy where restores:
            return Text("The only copy available here gets its original name back. This can bring a deleted file back on other devices. Nothing goes to the Trash.")
        case .useConflictCopy:
            return Text("The current file goes to this Mac’s Trash. The conflict copy takes its name. This replacement can sync to other devices.")
        }
    }

    var button: LocalizedStringKey {
        switch choice {
        case .keepBoth: "Keep Both"
        case .keepCurrent: files.count == 1 ? "Trash Conflict Copy" : "Trash \(files.count) Copies"
        case .useConflictCopy: restores ? "Restore Original Name" : "Replace Current File"
        }
    }
}

extension ConflictedFile {
    var currentFile: FileReference { FileReference(folderID: folderID, path: path) }
    var otherFile: FileReference { FileReference(folderID: folderID, path: conflictPath) }
    var availableFiles: [FileReference] {
        (current.changedAt == nil ? [] : [currentFile]) + (other.changedAt == nil ? [] : [otherFile])
    }
}

extension ConflictedFile.Version {
    func origin(thisDevice: String?) -> String? { device == thisDevice && device != nil ? String(localized: "this Mac") : device }
}
