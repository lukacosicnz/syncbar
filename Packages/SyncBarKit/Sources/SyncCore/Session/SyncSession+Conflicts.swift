import Foundation
import SyncthingKit

extension SyncSession {
    struct ConflictScan: Equatable {
        var sequence: Int64
        var globalFiles: Int
        var globalDeleted: Int
    }

    /// Above this many files, asking Syncthing for its whole index takes too long to wait for. Conflicts seen
    /// while the app was running are still listed.
    private static let searchLimit = 300_000
    /// Syncthing is asked about each of the first ones, that's as many as anyone settles one by one.
    private static let detailLimit = 100
    private static let conflictMarker = Data(".sync-conflict-".utf8)

    public func conflicts() async throws -> [ConflictedFile] {
        let client = try connected()
        var found: [ConflictedFile] = []
        let activeFolders = state.configuration?.folders ?? []
        let activeIDs = Set(activeFolders.map(\.id))
        conflictScans = conflictScans.filter { activeIDs.contains($0.key) }
        var snapshot: SyncSnapshot?
        for folder in activeFolders {
            var paths = memory.knownConflicts[folder.id] ?? []
            let status = state.folders[folder.id]
            let scanKey = status.flatMap { $0.state == "idle" && $0.sequence > 0 ? ConflictScan(sequence: $0.sequence, globalFiles: $0.globalFiles, globalDeleted: $0.globalDeleted) : nil }
            if (status?.globalFiles ?? 0) <= Self.searchLimit {
                if let scanKey, conflictScans[folder.id] == scanKey {
                    // Folder index hasn't changed since the last scan.
                } else if let data = try? await client.treeData(folder.id), let scanned = try? Self.conflictPaths(inJSON: data) {
                    paths = Set(scanned)
                    memory.knownConflicts[folder.id] = paths
                    if let scanKey { conflictScans[folder.id] = scanKey }
                }
            }
            guard !paths.isEmpty else { continue }
            let currentSnapshot = snapshot ?? {
                let built = makeSnapshot()
                snapshot = built
                return built
            }()
            guard let root = currentSnapshot.folder(folder.id)?.url else { continue }
            let files = FolderFiles(root: root)
            let rootIsGitData = files.rootIsGitData
            // Servers with encrypted copies don't change files. Of two devices, the one that didn't win has lost.
            let authors = folder.devices.filter(\.encryptionPassword.isEmpty).map(\.deviceID)
            for path in paths.sorted() {
                guard let parsed = ConflictedFile.parse(path), let original = try? files.url(parsed.original), let copy = try? files.url(path) else { continue }
                var current = files.version(at: original)
                var other = files.version(at: copy)
                if !rootIsGitData, current.changedAt != nil, found.count < Self.detailLimit, ConflictedFile.gitDirectory(in: parsed.original) == nil,
                   let author = try? await client.lastModifier(folder: folder.id, path: parsed.original) { current.device = name(of: author) }
                if let winner = authors.first(where: { $0.short == parsed.deviceShort }), authors.count == 2 { other.device = authors.first { $0 != winner }.flatMap { name(of: $0.short) } }
                // The one that won may have been changed or sent again since.
                if current.device == other.device { current.device = nil }
                var file = ConflictedFile(folderID: folder.id, folderName: folder.label.isEmpty ? folder.id : folder.label, path: parsed.original, conflictPath: path, current: current, other: other)
                file.rootIsGitData = rootIsGitData
                found.append(file)
            }
        }
        return found.sorted { ($0.other.changedAt ?? .distantPast, $0.conflictPath) > ($1.other.changedAt ?? .distantPast, $1.conflictPath) }
    }

    private func name(of short: String) -> String? { state.configuration?.devices.first { $0.deviceID.short == short }?.name }

    static func conflictPaths(in tree: [TreeEntry], prefix: String = "") -> [String] {
        var found: [String] = []
        collectConflictPaths(in: tree, prefix: prefix, into: &found)
        return found
    }

    private static func collectConflictPaths(in tree: [TreeEntry], prefix: String, into found: inout [String]) {
        for entry in tree {
            let path = prefix + entry.name
            if let children = entry.children {
                collectConflictPaths(in: children, prefix: path + "/", into: &found)
            } else if entry.name.contains(".sync-conflict-") {
                found.append(path)
            }
        }
    }

    /// Extracts `.sync-conflict-` leaf paths directly from `/rest/db/browse` JSON without decoding the full tree.
    static func conflictPaths(inJSON data: Data) throws -> [String] {
        if data.range(of: conflictMarker) == nil {
            if isJSONArrayEnvelope(data) { return [] }
            // Malformed or unexpected payload: let JSONDecoder report the error.
            return try conflictPaths(in: JSONDecoder().decode([TreeEntry].self, from: data))
        }
        if let scanned = ConflictTreeScanner.scan(data) { return scanned }
        return try conflictPaths(in: JSONDecoder().decode([TreeEntry].self, from: data))
    }

    private static func isJSONArrayEnvelope(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var start = 0, end = bytes.count
            while start < end, isASCIIWhitespace(bytes[start]) { start += 1 }
            while end > start, isASCIIWhitespace(bytes[end - 1]) { end -= 1 }
            return end - start >= 2 && bytes[start] == 0x5B && bytes[end - 1] == 0x5D
        }
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    /// Settles a conflict. Any displaced version goes to the local Trash.
    public func resolve(_ conflict: ConflictedFile, _ choice: ConflictChoice) async throws {
        guard let folder = makeSnapshot().folder(conflict.folderID) else { throw ActionError("That folder isn’t being synced anymore.") }
        let files = FolderFiles(root: folder.url, discard: discard)
        try files.resolve(conflict, choice)
        // Servers with encrypted copies may have kept the version that lost.
        if choice != .useConflictCopy, !folder.encryptedFor.isEmpty { files.touch(conflict.path) }
        memory.knownConflicts[conflict.folderID]?.remove(conflict.conflictPath)
        conflictScans[conflict.folderID] = nil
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
        forgetStuck(delivery)
        publish()
    }
}

/// Changes to files in a synced folder.
struct FolderFiles {
    var root: URL
    var rootIsGitData: Bool {
        ConflictedFile.gitDirectory(in: root.path) != nil || ConflictedFile.gitDirectory(in: root.resolvingSymlinksInPath().path) != nil
    }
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

    func version(at url: URL) -> ConflictedFile.Version {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)),
              attributes[.type] as? FileAttributeType == .typeRegular else { return .init() }
        return .init(changedAt: attributes[.modificationDate] as? Date, bytes: (attributes[.size] as? NSNumber)?.int64Value)
    }

    func resolve(_ conflict: ConflictedFile, _ choice: ConflictChoice) throws {
        guard ConflictedFile.parse(conflict.conflictPath)?.original == conflict.path else { throw ActionError("These files don’t form a conflict pair.") }
        guard conflict.gitDirectory == nil, !rootIsGitData else {
            throw ActionError("These files belong to Git. Back up and check the repository on each device before making changes.")
        }
        let current = try url(conflict.path)
        let copy = try url(conflict.conflictPath)
        let files = FileManager.default
        // The list can stay open while Syncthing, an editor or another decision changes either file.
        let currentVersion = version(at: current)
        let copyVersion = version(at: copy)
        guard copyVersion.changedAt != nil, currentVersion.changedAt != nil || kind(current) == nil,
              currentVersion.changedAt == conflict.current.changedAt, currentVersion.bytes == conflict.current.bytes,
              copyVersion.changedAt == conflict.other.changedAt, copyVersion.bytes == conflict.other.bytes else {
            throw ActionError("The files changed or are no longer available. Review the refreshed list before choosing again.")
        }
        switch choice {
        case .keepBoth:
            guard conflict.hasBoth else { throw ActionError("Only the conflict copy is available. Review it before restoring the original name.") }
            let saved = copy.deletingLastPathComponent().appending(path: conflict.savedCopyName)
            try files.moveItem(at: copy, to: saved)
        case .keepCurrent:
            // Deleting the copy would delete the file, on every server.
            guard conflict.hasBoth else { throw ActionError("The original isn’t on this Mac. Keep the conflict copy until you’ve checked the other devices.") }
            _ = try discard(copy)
        case .useConflictCopy:
            guard conflict.hasBoth else { return try files.moveItem(at: copy, to: current) }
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

/// Streaming UTF-8 JSON scanner for `/rest/db/browse` that allocates strings only for directories and matching
/// `.sync-conflict-` leaves. Returns `nil` to fall back to `JSONDecoder` on unusual key orders or syntax errors.
private struct ConflictTreeScanner {
    private static let nameKey: [UInt8] = Array("name".utf8)
    private static let childrenKey: [UInt8] = Array("children".utf8)
    private static let marker: [UInt8] = Array(".sync-conflict-".utf8)
    private static let maxDepth = 512

    private let bytes: UnsafeBufferPointer<UInt8>
    private var index = 0
    private var pathStack: [String] = []
    private var found: [String] = []

    private struct StringSlice {
        var start: Int
        var end: Int
        var hasEscape: Bool
    }

    static func scan(_ data: Data) -> [String]? {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var scanner = ConflictTreeScanner(bytes: bytes)
            guard scanner.scanArray(depth: 0) else { return nil }
            scanner.skipWhitespace()
            return scanner.index == bytes.count ? scanner.found : nil
        }
    }

    private mutating func scanArray(depth: Int) -> Bool {
        guard depth < Self.maxDepth else { return false }
        skipWhitespace()
        guard consume(0x5B) else { return false } // '['
        skipWhitespace()
        if consume(0x5D) { return true } // ']'
        while true {
            guard scanEntry(depth: depth) else { return false }
            skipWhitespace()
            if consume(0x2C) { continue } // ','
            return consume(0x5D) // ']'
        }
    }

    private mutating func scanEntry(depth: Int) -> Bool {
        skipWhitespace()
        guard consume(0x7B) else { return false } // '{'
        skipWhitespace()
        if consume(0x7D) { return false } // TreeEntry requires "name"
        var nameSlice: StringSlice?
        var hasChildren = false
        while true {
            skipWhitespace()
            guard let key = scanStringRaw() else { return false }
            if key.hasEscape { return false }
            skipWhitespace()
            guard consume(0x3A) else { return false } // ':'
            skipWhitespace()
            if equals(key, Self.nameKey) {
                if hasChildren { return false }
                guard let value = scanStringRaw() else { return false }
                nameSlice = value
            } else if equals(key, Self.childrenKey) {
                if index < bytes.count, bytes[index] == 0x6E { // 'n' -> null
                    guard consumeLiteral([0x6E, 0x75, 0x6C, 0x6C]) else { return false }
                } else {
                    guard let currentName = nameSlice, let dirName = decodeString(currentName) else { return false }
                    hasChildren = true
                    pathStack.append(dirName)
                    let ok = scanArray(depth: depth + 1)
                    pathStack.removeLast()
                    guard ok else { return false }
                }
            } else {
                guard skipValue(depth: depth + 1) else { return false }
            }
            skipWhitespace()
            if consume(0x2C) { continue } // ','
            guard consume(0x7D) else { return false } // '}'
            break
        }
        guard let nameSlice else { return false }
        if !hasChildren {
            if nameSlice.hasEscape {
                guard let name = decodeString(nameSlice) else { return false }
                if name.contains(".sync-conflict-") { appendMatch(name) }
            } else if containsMarker(nameSlice) {
                appendMatch(String(decoding: bytes[nameSlice.start..<nameSlice.end], as: UTF8.self))
            }
        }
        return true
    }

    private mutating func appendMatch(_ name: String) {
        if pathStack.isEmpty {
            found.append(name)
        } else {
            found.append(pathStack.joined(separator: "/") + "/" + name)
        }
    }

    private mutating func skipValue(depth: Int) -> Bool {
        guard depth < Self.maxDepth else { return false }
        skipWhitespace()
        guard index < bytes.count else { return false }
        switch bytes[index] {
        case 0x22: // '"'
            return scanStringRaw() != nil
        case 0x7B: // '{'
            index += 1
            skipWhitespace()
            if consume(0x7D) { return true }
            while true {
                skipWhitespace()
                guard scanStringRaw() != nil else { return false }
                skipWhitespace()
                guard consume(0x3A), skipValue(depth: depth + 1) else { return false }
                skipWhitespace()
                if consume(0x2C) { continue }
                return consume(0x7D)
            }
        case 0x5B: // '['
            index += 1
            skipWhitespace()
            if consume(0x5D) { return true }
            while true {
                guard skipValue(depth: depth + 1) else { return false }
                skipWhitespace()
                if consume(0x2C) { continue }
                return consume(0x5D)
            }
        case 0x74: // 't'
            return consumeLiteral([0x74, 0x72, 0x75, 0x65])
        case 0x66: // 'f'
            return consumeLiteral([0x66, 0x61, 0x6C, 0x73, 0x65])
        case 0x6E: // 'n'
            return consumeLiteral([0x6E, 0x75, 0x6C, 0x6C])
        case 0x2D, 0x30...0x39: // '-' or '0'...'9'
            let start = index
            while index < bytes.count {
                let b = bytes[index]
                if (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x2B || b == 0x2E || b == 0x65 || b == 0x45 {
                    index += 1
                } else {
                    break
                }
            }
            return index > start
        default:
            return false
        }
    }

    private mutating func scanStringRaw() -> StringSlice? {
        guard consume(0x22) else { return nil }
        let start = index
        var hasEscape = false
        while index < bytes.count {
            let b = bytes[index]
            if b == 0x22 {
                let end = index
                index += 1
                return StringSlice(start: start, end: end, hasEscape: hasEscape)
            }
            if b == 0x5C {
                hasEscape = true
                index += 2
                if index > bytes.count { return nil }
            } else {
                index += 1
            }
        }
        return nil
    }

    private func decodeString(_ slice: StringSlice) -> String? {
        if !slice.hasEscape {
            return String(decoding: bytes[slice.start..<slice.end], as: UTF8.self)
        }
        return try? JSONDecoder().decode(String.self, from: Data(bytes[(slice.start - 1)...slice.end]))
    }

    private func equals(_ slice: StringSlice, _ ascii: [UInt8]) -> Bool {
        let count = slice.end - slice.start
        guard count == ascii.count else { return false }
        for offset in 0..<count where bytes[slice.start + offset] != ascii[offset] { return false }
        return true
    }

    private func containsMarker(_ slice: StringSlice) -> Bool {
        let markerCount = Self.marker.count
        let limit = slice.end - markerCount
        guard limit >= slice.start else { return false }
        var pos = slice.start
        while pos <= limit {
            if bytes[pos] == 0x2E { // '.'
                var matched = true
                for offset in 1..<markerCount where bytes[pos + offset] != Self.marker[offset] {
                    matched = false
                    break
                }
                if matched { return true }
            }
            pos += 1
        }
        return false
    }

    private mutating func skipWhitespace() {
        while index < bytes.count {
            let b = bytes[index]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { index += 1 } else { break }
        }
    }

    private mutating func consume(_ byte: UInt8) -> Bool {
        guard index < bytes.count, bytes[index] == byte else { return false }
        index += 1
        return true
    }

    private mutating func consumeLiteral(_ expected: [UInt8]) -> Bool {
        guard index + expected.count <= bytes.count else { return false }
        for offset in 0..<expected.count where bytes[index + offset] != expected[offset] { return false }
        index += expected.count
        return true
    }
}
