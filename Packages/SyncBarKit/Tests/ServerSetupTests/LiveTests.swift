import CryptoKit
import Foundation
import SyncthingKit
import Testing
@testable import ServerSetup

private let serverName = ProcessInfo.processInfo.environment["SYNCBAR_TEST_SSH"]

/// Against a real server, over the network. Only runs if it's told which one:
///
///     SYNCBAR_TEST_SSH=user@server swift test --filter LiveTests
///
/// These install Syncthing for real and remove it again, so the server mustn't have one yet. They also
/// expect to be able to log in without a password.
@Suite(.serialized, .enabled(if: serverName != nil)) final class LiveTests: Sendable {
    private let target = SSHTarget(destination: serverName ?? "")
    private let request = ServerSetupRequest(
        target: SSHTarget(destination: serverName ?? ""), macID: FakeServer.mac, macName: #"Sam's "Mac" $(id) 👩‍💻"#, baseDirectory: "~/SyncBar Live Test")
    /// Files that only these tests need.
    private let folder = FileManager.default.temporaryDirectory.appending(path: "SyncBarLiveTests-\(UUID().uuidString)")

    init() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try #require(await traces() == [], "The server already has a Syncthing. These tests are only for one that doesn't.")
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// What a setup creates, as far as it's there.
    private func traces() async throws -> [String] {
        try await remote("""
            cd; for path in .local/bin/syncthing .local/state/syncthing .local/state/syncbar .config/syncthing .config/systemd/user/syncthing.service 'SyncBar Live Test'; do
              [ ! -e "$path" ] || echo "$path"
            done; pgrep -u "$(id -u)" -x syncthing; crontab -l 2>/dev/null | grep SyncBar; exit 0
            """)
    }

    private func remote(_ command: String) async throws -> [String] {
        let result = await ChildProcess.result(of: URL(filePath: "/usr/bin/ssh"), ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "--", target.destination, command], timeout: .seconds(20))
        #expect(result?.status == 0)
        return try #require(result).lines
    }

    private func show(_ title: String, _ outcome: FakeServer.Outcome, since start: Date) {
        print("LIVE \(title), \(String(format: "%.1f", Date.now.timeIntervalSince(start))) s: \(outcome.details), warnings: \(outcome.warnings), error: \(String(describing: outcome.error)), result: \(String(describing: outcome.result))")
    }

    @Test func fromNothingAndBack() async throws {
        let setup = ServerSetup(knownRelease: .bundled)
        var start = Date.now
        let first = await FakeServer.Outcome(setup.run(request))
        show("first run", first, since: start)
        #expect(first.error == nil)
        #expect(first.result?.installedSyncthing == true)
        #expect(first.result?.syncthingVersion == LinuxRelease.bundled.version)
        #expect(first.result?.baseDirectory == "~/SyncBar Live Test")

        start = .now
        let second = await FakeServer.Outcome(setup.run(request))
        show("second run", second, since: start)
        #expect(second.error == nil)
        #expect(second.result?.installedSyncthing == false)
        #expect(second.result?.deviceID == first.result?.deviceID)

        try await looksThroughTheTunnel(first.result?.deviceID)

        var changed = request
        changed.macName = "Renamed"
        changed.meetsOtherServers = false
        start = .now
        let third = await FakeServer.Outcome(setup.run(changed))
        show("changed", third, since: start)
        #expect(third.error == nil)
        let mac = try await RemoteDaemon(askPassHelper: nil).withClient(for: target, mayAsk: false) { client in
            try await client.configuration().devices.first { $0.deviceID == FakeServer.mac }
        }
        #expect(mac?.name == "Renamed")
        #expect(mac?.introducer == false)

        start = .now
        let removal = await FakeServer.Outcome(setup.remove(from: target))
        show("removal", removal, since: start)
        #expect(removal.error == nil)
        let rest = try await traces()
        #expect(rest == [])
    }

    private func looksThroughTheTunnel(_ id: DeviceID?) async throws {
        let daemon = RemoteDaemon(askPassHelper: nil)
        var start = Date.now
        let (configuration, status) = try await daemon.withClient(for: target, mayAsk: false) { client in
            (try await client.configuration(), try await client.status())
        }
        print("LIVE tunnel, \(String(format: "%.1f", Date.now.timeIntervalSince(start))) s: \(configuration.devices.map(\.name)), listening on \(configuration.gui.address)")
        #expect(status.myID == id)
        #expect(configuration.gui.address.hasPrefix("127.0.0.1:"))
        let mac = try #require(configuration.devices.first { $0.deviceID == FakeServer.mac })
        #expect(mac.name == request.macName)
        #expect(mac.autoAcceptFolders)
        #expect(mac.introducer)

        start = .now
        let task = Task {
            try await daemon.withClient(for: target, mayAsk: false) { client in
                while true { _ = try await client.events(since: 1_000_000, timeout: 30) }
            }
        }
        try await Task.sleep(for: .seconds(2))
        task.cancel()
        await #expect(throws: ServerSetupError.cancelled) { try await task.value }
        let left = await ChildProcess.result(of: URL(filePath: "/usr/bin/pgrep"), ["-f", "ssh -M -S /tmp/syncbar"])?.lines
        #expect(left == [])
    }

    /// A server that can't download anything, and a small program in place of Syncthing with the size of
    /// the real one.
    @Test func sendsTheDownloadThroughTheConnection() async throws {
        let program = folder.appending(path: "syncthing-linux-amd64-v9.1.0")
        try FileManager.default.createDirectory(at: program, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: FakeTools.shared.get().syncthing, toPath: program.appending(path: "syncthing").path(percentEncoded: false))
        try FakeServer.run("cd '\(folder.path(percentEncoded: false))' && head -c 15000000 /dev/urandom >\(program.lastPathComponent)/padding && COPYFILE_DISABLE=1 /usr/bin/tar -czf archive \(program.lastPathComponent)")
        let archive = folder.appending(path: "archive")
        let data = try Data(contentsOf: archive)
        let checksum = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()

        let setup = ServerSetup(knownRelease: LinuxRelease(version: "v9.1.0", assets: ["linux-amd64": .init(url: archive, sha256: checksum, size: Int64(data.count))]))
        var start = Date.now
        let outcome = await FakeServer.Outcome(setup.run(request))
        show("upload", outcome, since: start)
        #expect(outcome.error == nil)
        #expect(outcome.log.contains("Downloading Syncthing v9.1.0 on this Mac instead."))
        #expect(outcome.result?.deviceID == FakeServer.id)

        start = .now
        let removal = await FakeServer.Outcome(setup.remove(from: target))
        show("removal", removal, since: start)
        #expect(removal.error == nil)
        let rest = try await traces()
        #expect(rest == [])
    }

    @Test func leavesNothingWhenItIsCancelled() async throws {
        // Nobody answers at this address, so the download would take a while.
        let url = try #require(URL(string: "http://192.0.2.1/syncthing.tar.gz"))
        let setup = ServerSetup(knownRelease: LinuxRelease(version: "v9.1.0", assets: ["linux-amd64": .init(url: url, sha256: String(repeating: "0", count: 64), size: 1)]))
        for try await event in setup.run(request) {
            guard case .log(let line) = event, line.hasPrefix("Downloading") else { continue }
            let there = try await traces()
            #expect(there.contains(".local/state/syncbar"), "Otherwise this proves nothing")
            break
        }
        var rest = ["?"]
        for _ in 0..<10 where rest != [] {
            try await Task.sleep(for: .seconds(1))
            rest = try await traces()
        }
        #expect(rest == [])
    }

    // MARK: Connection

    @Test func explainsConnectionProblems() async throws {
        let setup = ServerSetup(knownRelease: .bundled)
        #expect(await FakeServer.Outcome(setup.remove(from: SSHTarget(destination: "no-such-host.invalid"))).error == .hostNotFound("no-such-host.invalid"))
        #expect(await FakeServer.Outcome(setup.remove(from: SSHTarget(destination: target.destination, port: 1))).error
            == .unreachable("Nothing answers SSH connections at this address and port."))
        // Offers no key at all, rather than a wrong one: servers ban those who guess.
        var keyless = setup
        keyless.ssh.extraArguments = ["-o", "PubkeyAuthentication=no"]
        #expect(await FakeServer.Outcome(keyless.remove(from: target)).error == .loginFailed)
    }

    @Test func leavesTheDecisionAboutUnknownServersToTheUser() async throws {
        let known = folder.appending(path: "known_hosts")
        let questions = folder.appending(path: "questions")
        let helper = folder.appending(path: "askpass")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$1\" >>'\(questions.path(percentEncoded: false))'\ncat '\(folder.path(percentEncoded: false))/answer'\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path(percentEncoded: false))
        // As if this Mac had never connected to the server before.
        let options = ["-o", "UserKnownHostsFile=\(known.path(percentEncoded: false))", "-o", "GlobalKnownHostsFile=/dev/null", "-o", "HostKeyAlias=live-test", "-o", "HashKnownHosts=no"]

        var silent = ServerSetup()
        silent.ssh.extraArguments = options
        #expect(await FakeServer.Outcome(silent.remove(from: target)).error == .hostKeyRejected)

        var asking = ServerSetup(askPassHelper: helper)
        asking.ssh.extraArguments = options
        try Data("no\n".utf8).write(to: folder.appending(path: "answer"))
        #expect(await FakeServer.Outcome(asking.remove(from: target)).error == .hostKeyRejected)

        try Data("yes\n".utf8).write(to: folder.appending(path: "answer"))
        let accepted = await FakeServer.Outcome(asking.remove(from: target))
        #expect(accepted.error == nil)
        #expect(accepted.warnings == ["SyncBar hasn’t set up anything on this server, so there’s nothing to remove."])
        let asked = try String(contentsOf: questions, encoding: .utf8)
        print("LIVE question: \(asked)")
        #expect(asked.contains("Are you sure you want to continue connecting"))

        // Another key under the same name.
        try FakeServer.run("cd '\(folder.path(percentEncoded: false))' && ssh-keygen -q -t ed25519 -N '' -f other && printf 'live-test %s\\n' \"$(cut -d ' ' -f 1,2 other.pub)\" >known_hosts")
        #expect(await FakeServer.Outcome(asking.remove(from: target)).error == .hostKeyChanged)
    }
}
