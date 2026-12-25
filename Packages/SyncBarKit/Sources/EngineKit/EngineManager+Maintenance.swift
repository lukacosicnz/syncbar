import Foundation
import SyncthingKit

extension EngineManager {
    /// Moves the web interface to a free port and returns it. The way out when another program has taken the
    /// port, because Syncthing only looks for a free one when it creates its configuration.
    ///
    /// Leaves the daemon running, also if it wasn't before.
    public func moveToFreePort() async throws(EngineError) -> Int {
        try await whileStopped { () throws(EngineError) in
            // Follow a link instead of replacing it: some people keep their configuration elsewhere.
            let file = SyncthingConfigFile.url(inHome: paths.home).resolvingSymlinksInPath()
            guard let xml = try? Data(contentsOf: file) else { throw .configurationFailed("“\(file.lastPathComponent)” can’t be read.") }
            do {
                let current = try SyncthingConfigFile(xml: xml)
                guard let port = FreePort.find(avoiding: current.endpoint?.port) else { throw EngineError.configurationFailed("No free port was found.") }
                let edited = try SyncthingConfigFile.replacingGUIAddress(in: xml, with: "\(Self.host(in: current.guiAddress)):\(port)")
                try SafeFile.write(edited, to: file, mode: 0o600)
                return port
            } catch let error as EngineError {
                throw error
            } catch { throw .configurationFailed("“\(file.lastPathComponent)” is damaged.") }
        }
    }

    /// Makes Syncthing build its index again from the files on disk. Your files, folders and devices stay as they are.
    ///
    /// The old index is renamed, not deleted, and the latest such backup is kept. Leaves the daemon running, also
    /// if it wasn't before.
    public func resetIndex() async throws(EngineError) {
        try await whileStopped { () throws(EngineError) in
            let suffix = Date.now.formatted(Date.VerbatimFormatStyle(
                format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)",
                locale: Locale(identifier: "en_US_POSIX"), timeZone: .current, calendar: Calendar(identifier: .gregorian)))
            // A leftover index from version 1 would be converted again and bring back years-old knowledge.
            for name in ["index-v2", "index-v0.14.0.db"] {
                let index = paths.home.appending(path: name, directoryHint: .isDirectory)
                guard SafeFile.exists(index) else { continue }
                let backup = "\(name).backup-\(suffix)"
                try SafeFile.rename(index, to: paths.home.appending(path: backup, directoryHint: .isDirectory))
                for old in entries(of: paths.home) where old.lastPathComponent.hasPrefix("\(name).backup-") && old.lastPathComponent != backup {
                    try? SafeFile.delete(old)
                }
            }
        }
    }

    /// Stops Syncthing and removes the launch agent, the binary and our log.
    ///
    /// Never touches Syncthing's home or any synced file, so installing again picks up where this left off.
    public func remove() async throws(EngineError) {
        try await agent.unload()
        try SafeFile.delete(paths.agentPlist)
        // An earlier `stop()` would otherwise outlive the agent and keep the next installation from starting.
        await agent.undoStop()
        // Syncthing leaves its predecessor behind as `syncthing.old` when it updates itself.
        for file in [paths.binary, paths.binary.appendingPathExtension("old")] { try SafeFile.delete(file) }
        rmdir(paths.binary.deletingLastPathComponent().path) // Only if it is empty now.
        log.delete()
    }

    /// Runs `work` while no Syncthing uses the home, then starts ours. A failure in between is no reason to leave
    /// a daemon stopped that was running before.
    private func whileStopped<Result>(_ work: () throws(EngineError) -> Result) async throws(EngineError) -> Result {
        let wasRunning = await agent.isLoaded
        try await agent.unload()
        let result: Result
        do { result = try HomeLock.whileHeld(in: paths.home, work) } catch {
            if wasRunning { try? await agent.start() }
            throw error
        }
        try await agent.start()
        return result
    }

    private func entries(of folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    }

    /// The part before the port. Someone who opened the web interface to their network keeps it that way.
    private static func host(in address: String) -> String {
        guard let colon = address.lastIndex(of: ":"), address[..<colon].wholeMatch(of: /[\w.\-*]*|\[[\w:.%]*\]/) != nil else { return "127.0.0.1" }
        return String(address[..<colon])
    }
}
