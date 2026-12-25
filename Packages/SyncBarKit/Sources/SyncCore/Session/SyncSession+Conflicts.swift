import Foundation
import SyncthingKit

extension SyncSession {
    /// Above this many files, asking Syncthing for its whole index takes too long to wait for. Conflicts seen
    /// while the app was running are still listed.
    private static let searchLimit = 300_000
    /// Syncthing is asked about each of the first ones, that's as many as anyone settles one by one.
    private static let detailLimit = 100

    public func conflicts() async throws -> [ConflictedFile] {
        let client = try connected()
        var found: [ConflictedFile] = []
        for folder in state.configuration?.folders ?? [] {
            var paths = memory.knownConflicts[folder.id] ?? []
            if (state.folders[folder.id]?.globalFiles ?? 0) <= Self.searchLimit, let tree = try? await client.tree(folder.id) {
                paths = Set(Self.conflictPaths(in: tree))
                memory.knownConflicts[folder.id] = paths
            }
            guard !paths.isEmpty, let root = makeSnapshot().folder(folder.id)?.url else { continue }
            let files = FolderFiles(root: root)
            // Servers with encrypted copies don't change files. Of two devices, the one that didn't win has lost.
            let authors = folder.devices.filter(\.encryptionPassword.isEmpty).map(\.deviceID)
            for path in paths.sorted() {
                guard let parsed = ConflictedFile.parse(path), let original = try? files.url(parsed.original), let copy = try? files.url(path) else { continue }
                var current = ConflictedFile.Version(changedAt: Self.changeDate(original))
                var other = ConflictedFile.Version(changedAt: Self.changeDate(copy))
                if found.count < Self.detailLimit, let author = try? await client.lastModifier(folder: folder.id, path: parsed.original) { current.device = name(of: author) }
                if let winner = authors.first(where: { $0.short == parsed.deviceShort }), authors.count == 2 { other.device = authors.first { $0 != winner }.flatMap { name(of: $0.short) } }
                // The one that won may have been changed or sent again since.
                if current.device == other.device { current.device = nil }
                found.append(ConflictedFile(folderID: folder.id, folderName: folder.label.isEmpty ? folder.id : folder.label, path: parsed.original, conflictPath: path, current: current, other: other))
            }
        }
        return found.sorted { ($0.other.changedAt ?? .distantPast, $0.conflictPath) > ($1.other.changedAt ?? .distantPast, $1.conflictPath) }
    }

    private func name(of short: String) -> String? { state.configuration?.devices.first { $0.deviceID.short == short }?.name }
    private static func changeDate(_ file: URL) -> Date? { (try? FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false)))?[.modificationDate] as? Date }

    static func conflictPaths(in tree: [TreeEntry], prefix: String = "") -> [String] {
        tree.flatMap { entry -> [String] in
            let path = prefix + entry.name
            if let children = entry.children { return conflictPaths(in: children, prefix: path + "/") }
            return entry.name.contains(".sync-conflict-") ? [path] : []
        }
    }

    /// Settles a conflict. The version that loses goes to the Trash, never away for good.
    public func resolve(_ conflict: ConflictedFile, _ choice: ConflictChoice) async throws {
        guard let folder = makeSnapshot().folder(conflict.folderID) else { throw ActionError("That folder isn’t being synced anymore.") }
        let files = FolderFiles(root: folder.url, discard: discard)
        try files.resolve(conflict, choice)
        // Servers with encrypted copies may have kept the version that lost.
        if choice == .keepCurrent, !folder.encryptedFor.isEmpty { files.touch(conflict.path) }
        memory.knownConflicts[conflict.folderID]?.remove(conflict.conflictPath)
        saveMemory(force: true)
        if !folder.configuration.watchesForChanges, let client { Task { try? await client.scan(conflict.folderID) } }
    }

    /// Servers with encrypted copies can't read what Syncthing knows about versions. They go by a number derived from it,
    /// and after a conflict the version that won can have the lower one. Such a server then keeps the other version
    /// for good. A change made on this Mac raises the number again.
    public func sendAgain(_ folderID: String, to server: DeviceID) async throws {
        let client = try connected()
        guard let folder = makeSnapshot().folder(folderID) else { throw ActionError("That folder isn’t being synced anymore.") }
        let files = FolderFiles(root: folder.url)
        let paths = try await client.remoteNeed(folder: folderID, device: server, limit: 1000).filter { !$0.deleted }.map(\.name).filter { files.touch($0) }
        guard !paths.isEmpty else { throw ActionError("There’s nothing on this Mac that could be sent again.") }
        try await client.scan(folderID, paths: paths)
        let delivery = Delivery(folder: folderID, server: server)
        standstills.forget(delivery)
        state.stuck[delivery] = nil
        publish()
    }
}

/// Changes to files in a synced folder.
struct FolderFiles {
    var root: URL
    /// Puts something into the Trash and says where it is now. Tests have a trash of their own.
    var discard: @Sendable (URL) throws -> URL? = FolderFiles.moveToTrash

    /// Moves the modification date on by a thousandth of a second. To Syncthing that's a new version, and nobody else
    /// will notice.
    @discardableResult
    func touch(_ path: String) -> Bool {
        guard let url = try? url(path) else { return false }
        return url.withUnsafeFileSystemRepresentation { name in
            var info = stat()
            guard let name, lstat(name, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
            var date = info.st_mtimespec
            date.tv_nsec += 1_000_000
            if date.tv_nsec >= 1_000_000_000 { (date.tv_sec, date.tv_nsec) = (date.tv_sec + 1, date.tv_nsec - 1_000_000_000) }
            return utimensat(AT_FDCWD, name, [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), date], AT_SYMLINK_NOFOLLOW) == 0
        }
    }

    func resolve(_ conflict: ConflictedFile, _ choice: ConflictChoice) throws {
        let current = try url(conflict.path)
        let copy = try url(conflict.conflictPath)
        let files = FileManager.default
        guard kind(copy) != nil else {
            throw ActionError("“\(copy.lastPathComponent)” isn’t on this Mac anymore. It may have been resolved on another device.")
        }
        let hasCurrent = kind(current) != nil, loser = choice == .keepCurrent ? copy : current
        // This is about two versions of a file. With a folder, everything in it would be gone, here and on the servers.
        guard kind(loser) != S_IFDIR else { throw ActionError("“\(loser.lastPathComponent)” is a folder. Decide in the Finder what you want to keep.") }
        switch choice {
        case .keepCurrent:
            // Deleting the copy would delete the file, on every server.
            guard hasCurrent else { throw ActionError("“\(current.lastPathComponent)” isn’t on this Mac anymore, so the other version is the only one left. Use that one instead.") }
            _ = try discard(copy)
        case .useConflictCopy:
            guard hasCurrent else { return try files.moveItem(at: copy, to: current) }
            let trashed = try discard(current)
            do { try files.moveItem(at: copy, to: current) } catch {
                // Put things back rather than leaving the folder without either version in place.
                if let trashed { try? files.moveItem(at: trashed, to: current) }
                throw error
            }
        }
    }

    @Sendable static func moveToTrash(_ url: URL) throws -> URL? {
        var result: NSURL?
        do { try FileManager.default.trashItem(at: url, resultingItemURL: &result) } catch let error as CocoaError where error.code == .featureUnsupported {
            throw ActionError("The disk with this folder has no Trash. Delete the version you don’t want in the Finder.")
        }
        return result as URL?
    }

    /// Paths come from other devices. Nothing outside the folder may ever be touched.
    func url(_ path: String) throws -> URL {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var url = root
        for part in parts {
            // A link on the way could lead anywhere. Syncthing doesn't follow those either.
            guard !["", ".", ".."].contains(part), url == root || kind(url) != S_IFLNK else { throw ActionError("This path isn’t valid.") }
            url.append(path: part)
        }
        return url
    }

    /// Whether it's a file, a folder or a link, or `nil` if there's nothing.
    private func kind(_ url: URL) -> mode_t? {
        var info = stat()
        return url.withUnsafeFileSystemRepresentation { $0.map { lstat($0, &info) } } == 0 ? info.st_mode & S_IFMT : nil
    }
}
