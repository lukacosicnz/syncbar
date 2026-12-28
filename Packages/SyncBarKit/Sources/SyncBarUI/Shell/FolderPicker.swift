import AppKit

/// The standard open panel, set up for choosing one folder.
enum FolderPicker {
    static func choose(prompt: String = "Choose", message: String? = nil, startingAt path: String? = nil, canCreateDirectories: Bool = true) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = canCreateDirectories
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        if let message { panel.message = message }
        if let path { panel.directoryURL = URL(filePath: path, directoryHint: .isDirectory) }
        let response = if let window = NSApp.keyWindow, window.canBecomeMain { await panel.beginSheetModal(for: window) } else { await panel.begin() }
        return response == .OK ? panel.url : nil
    }
}

extension URL {
    /// Asks the disk. The slash at the end, which `hasDirectoryPath` goes by, is missing from some that were dropped,
    /// and web addresses have one, too.
    var isFolder: Bool { isFileURL && ((try? resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? hasDirectoryPath) }
}
