import Foundation
import Synchronization
import SyncthingKit
import Testing
@testable import EngineKit

/// Collects what `install` reports.
private final class Steps: Sendable {
    private let steps = Mutex<[InstallStep]>([])
    var all: [InstallStep] { steps.withLock { $0 } }
    /// Without the numbers, and each step only once in a row.
    var names: [String] {
        all.map { String(describing: $0).split(separator: "(").first.map(String.init) ?? "" }.reduce(into: []) { if $0.last != $1 { $0.append($1) } }
    }
    func add(_ step: InstallStep) { steps.withLock { $0.append(step) } }
}

@Suite struct DownloadTests {
    private let sandbox: Sandbox
    private let archive = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    init() throws { sandbox = try Sandbox() }

    private func download(_ server: LoopbackServer, progress: @escaping @Sendable (Int64) -> Void = { _ in }) async throws -> Bool {
        let release = try await manager(server).latestRelease()
        nonisolated(unsafe) var verified = false
        try await Download.release(release, to: sandbox("archive.zip"), progress: progress) { verified = true }
        return verified
    }
    private func manager(_ server: LoopbackServer, _ page: String = "/latest") -> EngineManager {
        EngineManager(paths: sandbox.paths, launchd: FakeLaunchd().launchd, releaseFeed: server.address + page)
    }

    @Test func fetchesAndVerifies() async throws {
        let server = try await LoopbackServer()
        server.publish(archive, page: .init(body: archive, pieces: 30, pause: 0.02))
        let received = Mutex<[Int64]>([])
        let start = ContinuousClock.now
        #expect(try await download(server) { bytes in received.withLock { $0.append(bytes) } })
        let tenths = Int(start.duration(to: .now) / .milliseconds(100))
        #expect(try Data(contentsOf: sandbox("archive.zip")) == archive)
        let reports = received.withLock { $0 }
        #expect(reports == reports.sorted() && reports.last == 300_000)
        #expect((3...tenths + 2).contains(reports.count), "about ten a second, for at least 0.6 seconds")
    }

    @Test func refusesAnythingButTheAnnouncedFile() async throws {
        let server = try await LoopbackServer()
        for publish in [
            { server.publish(self.archive, sha256: String(repeating: "0", count: 64)) },
            { server.publish(self.archive, size: 299_999) }, // Longer than announced
            { server.publish(self.archive, size: 300_001) }, // Shorter than announced
        ] {
            publish()
            await #expect(throws: EngineError.checksumMismatch) { try await download(server) }
            try? FileManager.default.removeItem(at: sandbox("archive.zip"))
        }
    }

    /// A download that is canceled right at the start can be over before anyone waits for it.
    @Test(.timeLimit(.minutes(1))) func endsEvenIfItWasCancelledBeforeItBegan() async throws {
        let transfer = Transfer(destination: sandbox("archive.zip"), expectedSize: 1) { _ in }
        let session = URLSession(configuration: .ephemeral, delegate: transfer, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: try #require(URL(string: "http://127.0.0.1:9/archive.zip")))
        task.cancel()
        try await Task.sleep(for: .milliseconds(200))
        await #expect(throws: EngineError.cancelled) { try await transfer.run(task).get() }
    }

    @Test func explainsNetworkTrouble() async throws {
        let server = try await LoopbackServer()
        func failure(_ status: Int) async -> String {
            server.serve(.init(status: status), at: "/latest")
            do { _ = try await manager(server).latestRelease() } catch { return error.localizedDescription }
            return "worked"
        }
        #expect(await failure(403).contains("too many requests"))
        #expect(await failure(429).contains("too many requests"))
        #expect(await failure(500).contains("(500)"))

        server.publish(archive, page: .init(status: 404, body: Data("Not Found".utf8)))
        let missing = await #expect(throws: EngineError.self) { try await download(server) }
        #expect(missing?.localizedDescription.contains("(404)") == true)
        server.publish(archive, page: .init(body: archive.prefix(1000), announcedSize: archive.count)) // The connection breaks off.
        await #expect(throws: EngineError.offline) { try await download(server) }

        let nobody = EngineManager(paths: sandbox.paths, launchd: FakeLaunchd().launchd, releaseFeed: "http://nowhere.invalid/latest")
        await #expect(throws: EngineError.offline) { try await nobody.latestRelease() }
        #expect(EngineError(downloading: CocoaError(.fileWriteOutOfSpace)) == .diskFull)
        #expect(EngineError(downloading: URLError(.cannotWriteToFile, userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC) as NSError])) == .diskFull)
    }
}

/// One after the other, because each looks for temporary folders that the others would have at the same time.
@Suite(.serialized) struct InstallTests {
    private let sandbox: Sandbox
    private let paths: EnginePaths
    private let launchd: FakeLaunchd
    private let steps = Steps()

    init() throws {
        sandbox = try Sandbox()
        launchd = FakeLaunchd()
        paths = sandbox.paths(label: launchd.label)
    }

    private func manager(_ server: LoopbackServer) -> EngineManager {
        EngineManager(paths: paths, launchd: launchd.launchd, releaseFeed: server.address + "/latest")
    }
    private func install(_ server: LoopbackServer) async throws { try await manager(server).install { steps.add($0) } }
    /// Temporary folders of installations. Shared with everything else on this Mac, so compare before and after.
    private func workshops() -> Set<String> {
        let folder = (try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: sandbox.folder, create: true)) ?? sandbox.folder
        defer { try? FileManager.default.removeItem(at: folder) }
        let all = (try? FileManager.default.contentsOfDirectory(at: folder.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        return Set(all.filter { $0.appending(path: "syncthing.zip").exists || $0.appending(path: "unpacked").exists }.map(\.path))
    }

    @Test func namesThisMacAsItsOwnerDoes() {
        let own = "WULOVKX-V3KSVG5-NTQTZVQ-J2YZCDE-KGDNGAU-U54UTHS-2KJTGAN-CVGHVQI"
        let xml = #"<configuration><device id="\#(own)" name="Sams-MBP.local" compression="metadata"/><defaults><device id="" compression="metadata"/></defaults></configuration>"#
        #expect(EngineManager.settled(xml, computerName: "Sam’s <\"Mac\"> & Co").contains(#"name="Sam’s &lt;&quot;Mac&quot;&gt; &amp; Co" compression"#))
        #expect(EngineManager.settled(xml, computerName: nil) == xml)
        #expect(EngineManager.settled("<nothing/>", computerName: "Sam") == "<nothing/>")
    }

    @Test(.enabled(if: Official.archive != nil)) func installsFromScratch() async throws {
        let server = try await LoopbackServer()
        server.publish(try Data(contentsOf: #require(Official.archive)))
        try await install(server)

        #expect(steps.names == ["lookingUpRelease", "downloading", "verifying", "installing", "starting"])
        let size = try Int64(Data(contentsOf: #require(Official.archive)).count)
        #expect(steps.all.contains(.downloading(received: size, total: size)))
        let engine = manager(server)
        #expect(engine.isInstalled)
        try engine.verifyBinary()
        #expect(await engine.binaryVersion() == "v2.2.0")
        #expect(paths.binary.permissions == 0o755 && !SafeFile.isQuarantined(paths.binary))
        #expect(sandbox.files(in: "Engine") == ["syncthing"])
        #expect(launchd.calls == ["enable", "bootstrap"])

        // The configuration is Syncthing's own default except for the browser and the name.
        #expect(paths.home.permissions == 0o700)
        let file = SyncthingConfigFile.url(inHome: paths.home)
        #expect(file.permissions == 0o600)
        let xml = try #require(file.text)
        #expect(xml.contains("<startBrowser>false</startBrowser>") && xml.contains("<globalAnnounceEnabled>true</globalAnnounceEnabled>"))
        #expect(try SyncthingConfigFile(home: paths.home).endpoint?.isLoopback == true)
        #expect(sandbox.files(in: "home").contains("key.pem"))

        // A second time there is nothing to do, and nothing gets interrupted.
        try await install(server)
        #expect(server.requests.count { $0.hasSuffix(".zip") } == 1)
        #expect(launchd.calls == ["enable", "bootstrap", "enable"])
        #expect(file.text == xml)
    }

    @Test(.enabled(if: Official.archive != nil)) func replacesAnOlderVersionAndKeepsTheConfiguration() async throws {
        let server = try await LoopbackServer()
        try sandbox.write(configuration(), to: "home/config.xml")
        try sandbox.writeFakeBinary(version: "v2.1.0") // Not signed, so not to be trusted either.
        _ = try manager(server).refreshPlist()
        launchd.state.withLock { $0.job = .init(pid: 77) }
        server.publish(try Data(contentsOf: #require(Official.archive)))

        try await install(server)
        #expect(await manager(server).binaryVersion() == "v2.2.0")
        #expect(launchd.calls == ["bootout", "enable", "bootstrap"], "stopped while the binary changes, never disabled")
        #expect(sandbox("home/config.xml").text == configuration())
        #expect(sandbox.files(in: "home") == ["config.xml"])
    }

    @Test(.enabled(if: Official.binary != nil)) func repairsAnInstallationWithoutTheInternet() async throws {
        let server = try await LoopbackServer() // Serves nothing.
        try sandbox.write(configuration(), to: "home/config.xml")
        try FileManager.default.createDirectory(at: paths.binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: #require(Official.binary), to: paths.binary)
        try await install(server)
        #expect(manager(server).isInstalled && launchd.isLoaded)
        #expect(steps.names == ["lookingUpRelease", "installing", "starting"])
    }

    @Test func neverRunsWhatTheSyncthingProjectDidNotSign() async throws {
        // Right size, right checksum, wrong author.
        let folder = "syncthing-macos-universal-v2.2.0"
        try sandbox.writeFakeBinary(to: "\(folder)/syncthing")
        let zipped = await Command.run(Command(program: "/usr/bin/ditto", arguments: ["-c", "-k", "--keepParent", sandbox(folder).path, sandbox("fake.zip").path]))
        try #require(zipped.succeeded)
        let server = try await LoopbackServer()
        server.publish(try Data(contentsOf: sandbox("fake.zip")))

        let before = workshops()
        let error = await #expect(throws: EngineError.self) { try await install(server) }
        #expect(error?.localizedDescription.contains("isn’t signed at all") == true)
        #expect(sandbox.files() == ["fake.zip", folder] && launchd.calls.isEmpty, "only what this test made itself")
        #expect(workshops().subtracting(before).isEmpty)
    }

    /// An old build is signed just as well as a new one.
    @Test(.enabled(if: Official.archive != nil)) func refusesAnOlderVersionThanAnnounced() async throws {
        let server = try await LoopbackServer()
        server.publish(try Data(contentsOf: #require(Official.archive)), version: "v2.3.0")
        let error = await #expect(throws: EngineError.self) { try await install(server) }
        #expect(error?.localizedDescription.contains("v2.2.0 instead of v2.3.0") == true)
        #expect(sandbox.files().isEmpty && launchd.calls.isEmpty)
    }

    @Test func aBrokenArchiveChangesNothing() async throws {
        let server = try await LoopbackServer()
        server.publish(Data("this is not a zip file".utf8))
        let before = workshops()
        let error = await #expect(throws: EngineError.self) { try await install(server) }
        #expect(error?.localizedDescription.contains("couldn’t be unpacked") == true)
        #expect(sandbox.files().isEmpty && launchd.calls.isEmpty)
        #expect(workshops().subtracting(before).isEmpty)
    }

    @Test func cancellingCleansUp() async throws {
        let server = try await LoopbackServer()
        let archive = Data(count: 1_000_000)
        server.publish(archive, page: .init(body: archive, pieces: 100, pause: 0.1))
        let before = workshops()
        let engine = manager(server)
        let steps = steps
        let task = Task { try await engine.install { steps.add($0) } }
        func isUnderWay() -> Bool { steps.all.contains { if case .downloading(let received, _) = $0 { received > 0 } else { false } } }
        for _ in 0..<500 where !isUnderWay() { try await Task.sleep(for: .milliseconds(20)) }
        try #require(isUnderWay())
        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: EngineError.cancelled) { try await task.value }
        #expect(start.duration(to: .now) < .seconds(8), "doesn't wait for the ten seconds the download would take")
        #expect(sandbox.files().isEmpty && launchd.calls.isEmpty)
        #expect(workshops().subtracting(before).isEmpty)
    }

    @Test(.enabled(if: Official.archive != nil)) func putsTheOldDaemonBackToWorkWhenReplacingFails() async throws {
        let server = try await LoopbackServer()
        try sandbox.write(configuration(), to: "home/config.xml")
        try sandbox.writeFakeBinary(version: "v2.1.0")
        _ = try manager(server).refreshPlist()
        launchd.state.withLock { $0.job = .init(pid: 77) }
        server.publish(try Data(contentsOf: #require(Official.archive)))
        let folder = paths.binary.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        await #expect(throws: EngineError.notWritable(path: paths.binary.path)) { try await install(server) }
        #expect(await manager(server).agent.status() == .running(pid: 501))
        #expect(await manager(server).binaryVersion() == "v2.1.0")
    }
}
