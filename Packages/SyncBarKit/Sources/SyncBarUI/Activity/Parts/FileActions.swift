import AppKit
import SwiftUI
import SyncCore
import UniformTypeIdentifiers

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
    /// Opens a file in the app that shows or edits it. It may come from another device, so this must never run anything:
    /// a script opens in an editor, and an app or a link to somewhere else is only selected in the Finder.
    static func open(_ url: URL) {
        let file = url.resolvingSymlinksInPath()
        guard let app = viewer(for: file) else { return reveal([url]) }
        NSWorkspace.shared.open([file], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    private static func viewer(for file: URL) -> URL? {
        // The settings of Terminal can contain a command.
        let risky = [.application, .internetLocation, .resolvable, UTType("com.apple.terminal.settings"), UTType("com.sun.java-archive")].compactMap(\.self)
        guard let type = try? file.resourceValues(forKeys: [.contentTypeKey]).contentType, !risky.contains(where: { type.conforms(to: $0) }) else { return nil }
        // Without a role, a script would get the app that runs it, such as Terminal.
        return LSCopyDefaultApplicationURLForURL(file as CFURL, type.conforms(to: .script) ? .editor : [.viewer, .editor], nil)?.takeRetainedValue() as URL?
    }

    /// Whether the files are still there is for the Finder to find out. Looking from here could make macOS ask
    /// for access to the folder.
    static func reveal(_ urls: [URL]) {
        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }
}
