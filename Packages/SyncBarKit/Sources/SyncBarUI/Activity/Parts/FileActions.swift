import AppKit
import SwiftUI
import SyncCore

/// An item in a synced folder, as the actions on it need to know it.
struct FileReference: Hashable {
    var folderID: String
    var path: String
    /// Deleted, or not here yet. Its folder can still be shown.
    var isMissing = false
}

/// The commands every list offers for the items in it.
struct FileActions: View {
    var files: [FileReference]
    @Environment(AppModel.self) private var model

    var body: some View {
        let urls = files.compactMap { model.snapshot.url(of: $0) }
        Button(files.allSatisfy(\.isMissing) ? "Show Folder in Finder" : "Show in Finder", systemImage: "folder") { Finder.reveal(urls) }.disabled(urls.isEmpty)
        Button(urls.count > 1 ? "Copy Paths" : "Copy Path", systemImage: "document.on.document") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
        }
        .disabled(paths.isEmpty)
    }

    private var paths: [String] {
        files.compactMap { file in model.snapshot.folder(file.folderID)?.url.appending(path: file.path).path(percentEncoded: false) }
    }
}

extension SyncSnapshot {
    /// What to select in the Finder for a file; `nil` if its folder isn't synced anymore.
    func url(of file: FileReference) -> URL? {
        guard let folder = folder(file.folderID) else { return nil }
        return file.isMissing ? folder.url : folder.url.appending(path: file.path)
    }
}

enum Finder {
    /// Whether the files are still there is for the Finder to find out. Looking from here could make macOS ask
    /// for access to the folder.
    static func reveal(_ urls: [URL]) {
        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }
}
