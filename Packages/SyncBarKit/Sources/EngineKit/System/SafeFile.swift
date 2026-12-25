import Foundation

/// File changes that are either complete or didn't happen, and that say which path was the problem.
enum SafeFile {
    /// Writes next to the destination and renames, so a crash or a full disk never leaves half a file.
    /// The permissions are in place before the first byte, because one of these files holds an API key.
    static func write(_ data: Data, to destination: URL, mode: mode_t) throws(EngineError) {
        let folder = destination.deletingLastPathComponent()
        let draft = folder.appending(path: ".\(destination.lastPathComponent).\(UUID().uuidString)")
        let descriptor = open(draft.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
        guard descriptor >= 0 else { throw .notWritable(path: folder.path) }
        defer { unlink(draft.path) }
        fchmod(descriptor, mode) // `open` lets the umask take permissions away.
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch { throw .notWritable(path: folder.path) }
        try rename(draft, to: destination)
    }

    /// Replaces the destination in a single step: there is no moment without a file.
    static func rename(_ source: URL, to destination: URL) throws(EngineError) {
        guard Darwin.rename(source.path, destination.path) == 0 else { throw .notWritable(path: destination.path) }
    }

    static func createFolder(_ folder: URL, mode: Int = 0o755) throws(EngineError) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: mode])
        } catch { throw .notWritable(path: folder.path) }
    }

    /// Deleting something that isn't there counts as done.
    static func delete(_ file: URL) throws(EngineError) {
        do {
            try FileManager.default.removeItem(at: file)
        } catch CocoaError.fileNoSuchFile {
        } catch { throw .notWritable(path: file.path) }
    }

    /// launchd refuses plists that carry the "downloaded from the internet" mark, and macOS asks about
    /// programs that do. Files made by an app that was itself downloaded can inherit it.
    static func clearQuarantine(_ file: URL) { removexattr(file.path, "com.apple.quarantine", XATTR_NOFOLLOW) }

    static func isQuarantined(_ file: URL) -> Bool { getxattr(file.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0 }

    static func exists(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }
}
