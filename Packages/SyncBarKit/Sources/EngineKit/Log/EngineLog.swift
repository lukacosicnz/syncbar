import Foundation

/// The file launchd appends everything Syncthing prints to.
struct EngineLog: Sendable, Equatable {
    let url: URL

    /// launchd never trims the file. Syncthing writes little when all is well, but one that can't start adds
    /// about ten megabytes a day.
    static let sizeLimit = 5_000_000

    /// The file before the current one.
    var previous: URL { url.appendingPathExtension("1") }

    private var size: Int { (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0 }
    var isTooBig: Bool { size > Self.sizeLimit }

    /// Sets a big log aside. Only while the daemon is stopped, because a running one would go on writing to
    /// the file that was moved. Failing at housekeeping is no reason not to start, so it fails silently.
    func prepareForStart() {
        try? SafeFile.createFolder(url.deletingLastPathComponent())
        if isTooBig { try? SafeFile.rename(url, to: previous) }
    }

    func delete() {
        for file in [url, previous] { try? SafeFile.delete(file) }
        rmdir(url.deletingLastPathComponent().path) // Ours, and `rmdir` only removes it if nothing else is in there.
    }

    /// The end of the file, starting with a complete line. Never reads more than `limit` bytes.
    func tail(bytes limit: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return "" }
        let start = end > UInt64(limit) ? end - UInt64(limit) : 0
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return "" }
        let text = String(decoding: data, as: UTF8.self)
        guard start > 0, let firstBreak = text.firstIndex(where: \.isNewline) else { return text }
        return String(text[text.index(after: firstBreak)...])
    }

    func tail(lines count: Int) -> String {
        guard count > 0 else { return "" }
        // Log lines are 100 to 200 bytes long. This leaves room for a crash's stack trace.
        return tail(bytes: min(max(count * 500, 100_000), 5_000_000))
            .split(whereSeparator: \.isNewline).suffix(count).joined(separator: "\n")
    }
}
