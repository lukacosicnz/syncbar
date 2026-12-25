import Foundation
import SyncthingKit

extension EngineManager {
    /// The newest official release that runs on this Mac.
    public func latestRelease() async throws(EngineError) -> EngineRelease {
        guard let url = URL(string: releaseFeed) else { throw .downloadFailed("The address of the release list is invalid.") }
        return try ReleaseFeed.release(from: try await Download.data(from: url))
    }

    /// Downloads Syncthing, verifies it, puts it in place and starts it.
    ///
    /// Works just as well over an existing installation, an older one or half of one: each step looks at what is
    /// already there and does only what is missing. An existing configuration is never touched.
    ///
    /// Cancelling the task ends it with an error and leaves everything as it was, up to the point where the new
    /// binary replaces the old one. From there on it always finishes, because stopping between the two would
    /// leave nothing running. `progress` is called on any thread.
    public func install(progress: @escaping @Sendable (InstallStep) -> Void) async throws(EngineError) {
        progress(.lookingUpRelease)
        let release = try await releaseToDownload()
        try Self.stopIfCancelled()
        let folder = paths.binary.deletingLastPathComponent()
        try SafeFile.createFolder(folder)
        defer { rmdir(folder.path) } // Only succeeds if nothing made it there.

        let workshop = try makeWorkshop()
        defer { try? FileManager.default.removeItem(at: workshop) }
        var newBinary: URL?
        if let release { newBinary = try await fetch(release, in: workshop, progress) }
        try Self.stopIfCancelled()

        progress(.installing)
        try await createConfigurationIfMissing(using: newBinary ?? paths.binary)
        try await putInPlace(newBinary)
        progress(.starting)
        try await agent.start()
    }

    /// `nil` when the binary we have is as good as anything a download could bring.
    private func releaseToDownload() async throws(EngineError) -> EngineRelease? {
        let installed = (try? verifyBinary()) == nil ? nil : await binaryVersion().flatMap(EngineVersion.init)
        do {
            let latest = try await latestRelease()
            guard let installed, let newest = EngineVersion(latest.version), installed >= newest else { return latest }
            return nil
        } catch {
            // Being offline is no obstacle to repairing an installation that has its binary.
            if installed != nil, !Task.isCancelled { return nil }
            throw error
        }
    }

    /// Downloads, checks and unpacks a release. Nothing outside `workshop` changes.
    private func fetch(_ release: EngineRelease, in workshop: URL, _ progress: @escaping @Sendable (InstallStep) -> Void) async throws(EngineError) -> URL {
        // Room for the archive and what is inside it, with some left for Syncthing to work with.
        if let free = Self.freeSpace(at: workshop), free / 5 < release.size { throw .diskFull }
        let archive = workshop.appending(path: "syncthing.zip")
        progress(.downloading(received: 0, total: release.size))
        try await Download.release(release, to: archive) { progress(.downloading(received: $0, total: release.size)) } verifying: { progress(.verifying) }
        try Self.stopIfCancelled()

        let unpacked = workshop.appending(path: "unpacked", directoryHint: .isDirectory)
        let result = await Command.run(Command(program: "/usr/bin/ditto", arguments: ["-x", "-k", "--noqtn", archive.path, unpacked.path], timeout: 300))
        guard result.succeeded else { throw result.text.contains("No space left") ? .diskFull : .downloadFailed("The archive couldn’t be unpacked.") }
        // syncthing-macos-universal-v2.2.0/syncthing
        let folders = (try? FileManager.default.contentsOfDirectory(at: unpacked, includingPropertiesForKeys: nil)) ?? []
        guard let binary = folders.map({ $0.appending(path: "syncthing") }).first(where: SafeFile.exists) else {
            throw .downloadFailed("The archive doesn’t contain Syncthing.")
        }
        try BinarySignature.verify(binary)
        chmod(binary.path, 0o755)
        SafeFile.clearQuarantine(binary)
        // The proof that it runs on this version of macOS, before it takes the place of one that does.
        guard let version = await Self.version(of: binary) else { throw .downloadFailed("Version \(release.version) doesn’t run on this version of macOS.") }
        // Old builds with known holes are signed just as well.
        guard let actual = EngineVersion(version), let announced = EngineVersion(release.version), actual >= announced else {
            throw .downloadFailed("The archive contains version \(version) instead of \(release.version).")
        }
        return binary
    }

    /// Swaps in the new binary and plist. The daemon is only stopped if there is something to swap, and put
    /// back to work if that fails.
    private func putInPlace(_ newBinary: URL?) async throws(EngineError) {
        let wasRunning = await agent.isLoaded
        do {
            if let newBinary {
                // Some versions of macOS won't start a loaded job again once its binary has been exchanged.
                try await agent.unload()
                try SafeFile.rename(newBinary, to: paths.binary)
            }
            if try refreshPlist() { try await agent.unload() }
        } catch {
            if wasRunning { try? await agent.start() }
            throw error
        }
    }

    /// Lets Syncthing create its keys and a default configuration, but only if there is none.
    private func createConfigurationIfMissing(using binary: URL) async throws(EngineError) {
        let file = SyncthingConfigFile.url(inHome: paths.home)
        guard !SafeFile.exists(file) else { return }
        try SafeFile.createFolder(paths.home, mode: 0o700)
        // Keeps the keys if there are any: a configuration can get lost while they survive. Also looks for free
        // ports, which happens this once and never again.
        let result = await Command.run(Command(program: binary.path, arguments: ["generate", "--home=\(paths.home.path)"], timeout: 60))
        guard result.succeeded, let xml = try? Data(contentsOf: file) else {
            let reason = result.text.split(whereSeparator: \.isNewline).last.map { LogEntry($0).message }
            throw .configurationFailed(reason.map { "Syncthing says: \($0)" } ?? "Syncthing couldn’t create it.")
        }
        let settled = Self.settled(String(decoding: xml, as: UTF8.self), computerName: Host.current().localizedName)
        try SafeFile.write(Data(settled.utf8), to: file, mode: 0o600)
    }

    /// The two things about a new configuration that Syncthing can't know better.
    static func settled(_ xml: String, computerName: String?) -> String {
        // Whoever runs this Syncthing by hand one day shouldn't have a browser window pop up every time.
        var xml = xml.replacing("<startBrowser>true</startBrowser>", with: "<startBrowser>false</startBrowser>", maxReplacements: 1)
        // Servers and other devices will show this Mac by name. Its owner calls it "Sam's MacBook Pro", not "Sams-MBP.local".
        if let computerName, !computerName.isEmpty, let device = xml.firstMatch(of: /<device id="[A-Z2-7-]{63}" name="([^"]*)"/) {
            let escaped = computerName.replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;").replacing("\"", with: "&quot;")
            xml.replaceSubrange(device.1.startIndex..<device.1.endIndex, with: escaped)
        }
        return xml
    }

    /// A folder on the same volume as the binary, so that moving it into place is a single step.
    private func makeWorkshop() throws(EngineError) -> URL {
        let folder = paths.binary.deletingLastPathComponent()
        do {
            return try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        } catch { throw .notWritable(path: folder.path) }
    }

    private static func freeSpace(at url: URL) -> Int64? {
        let free = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        return free.flatMap { $0 > 0 ? $0 : nil } // Zero is what volumes say that can't tell.
    }

    private static func stopIfCancelled() throws(EngineError) { if Task.isCancelled { throw .cancelled } }
}
