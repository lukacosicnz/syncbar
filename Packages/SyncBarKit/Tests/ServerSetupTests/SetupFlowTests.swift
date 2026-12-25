import Foundation
import SyncthingKit
import Testing
@testable import ServerSetup

/// Runs the real script from start to end, see `FakeServer`. One at a time, to go easy on the Mac.
@Suite(.serialized) struct SetupFlowTests {
    private static let details = [
        "Linux, x86-64", "Installed Syncthing 9.1.0", "Runs in the background and starts with the server", "Syncthing is running",
        "Folders from “Test Mac” go to ~/Sync",
    ]

    @Test(arguments: ["/bin/dash", "/bin/bash", "/bin/ksh"])
    func setsUpAnEmptyServer(_ shell: String) async throws {
        let server = try FakeServer(shell: shell)
        try server.set("greeting", "Welcome to testbox!\n\u{1B}[31mbegin install\u{1B}[0m\nLast login: yesterday ")
        let setup = await server.setUp()

        #expect(setup.error == nil)
        #expect(setup.steps == zip(ServerSetupStep.allCases, Self.details).flatMap { [.began($0), .finished($0, detail: $1)] })
        #expect(setup.warnings == [])
        #expect(Array(setup.log.prefix(3)) == ["Welcome to testbox!", "begin install", "Last login: yesterday "])
        #expect(setup.events.last == .completed(ServerSetupResult(
            deviceID: FakeServer.id, name: "testbox", syncthingVersion: "v9.1.0", addresses: ["dynamic"], baseDirectory: "~/Sync", installedSyncthing: true)))

        #expect(server.exists(".local/bin/syncthing"))
        #expect(server.exists("Sync"))
        #expect(server.state("linger") != nil)
        let leftovers = try server.inventory().filter { $0.contains("syncbar/") }.map { $0.split(separator: " ").last }
        #expect(leftovers == ["./.local/state/syncbar/manifest"])
        // The web interface's password is in there, for the owner of the account and nobody else.
        #expect(try #require(server.text(".local/state/syncbar/manifest")).contains(/\nweb-user=tester\nweb-password=[0-9a-f]{32}\n/))
        #expect(server.permissions(".local/state/syncbar/manifest") == 0o600)
        #expect(try #require(server.text(".config/systemd/user/syncthing.service")).contains(
            "ExecStart=\"\(server.homePath)/.local/bin/syncthing\" serve --no-browser --no-restart \"--home=\(server.homePath)/.local/state/syncthing\"\n"))
        #expect(try server.settings("config devices \(FakeServer.mac) name get") == "Test Mac")
        #expect(try server.settings("config devices \(FakeServer.mac) compression get") == "always")
        #expect(try server.settings("config devices \(FakeServer.mac) auto-accept-folders get") == "true")
        #expect(try server.settings("config devices \(FakeServer.mac) introducer get") == "true")
        #expect(try server.settings("config defaults folder path get") == server.homePath + "/Sync")
    }

    @Test func aSecondRunChangesNothing() async throws {
        let server = try FakeServer()
        #expect(await server.setUp().error == nil)
        let before = try server.inventory()

        let again = await server.setUp()
        #expect(again.error == nil)
        let after = try server.inventory()
        #expect(after == before)
        #expect(again.details == [
            "Linux, x86-64", "Syncthing 9.1.0 is already installed", "Uses the Syncthing setup that’s already there", "Syncthing is already running",
            "Folders from “Test Mac” go to ~/Sync",
        ])
        #expect(again.result?.installedSyncthing == false)
    }

    @Test func aSecondRunAppliesWhatIsDifferent() async throws {
        let server = try FakeServer()
        #expect(await server.setUp().error == nil)
        let name = #"Sam's "Mac" $(id) 50%"#
        let again = await server.setUp(server.request(name: name, base: "~/My Files", isUntrusted: true, meetsOtherServers: false))

        #expect(again.error == nil)
        #expect(again.details.last == "Encrypted copies from “\(name)” go to ~/My Files")
        #expect(again.result?.baseDirectory == "~/My Files")
        #expect(server.exists("My Files"))
        #expect(try server.settings("config devices \(FakeServer.mac) name get") == name)
        #expect(try server.settings("config devices \(FakeServer.mac) introducer get") == "false")
        #expect(try server.settings("config defaults folder path get") == server.homePath + "/My Files")
        #expect(server.permissions(".local/state/syncbar/manifest") == 0o600)
    }

    @Test(arguments: ["/bin/zsh", "/bin/bash"])
    func doesTheSameByHand(_ terminal: String) async throws {
        let server = try FakeServer()
        let commands = server.setup().manualCommands(for: server.request(name: "Sam's Mac!"))
        let output = try server.paste(commands, into: terminal)
        #expect(output == """
            [ok] Linux, x86-64
            Downloading \(server.release.assets["linux-amd64"]?.url.absoluteString ?? "")
            [ok] Installed Syncthing 9.1.0
            [ok] Runs in the background and starts with the server
            [ok] Syncthing is running
            [ok] Folders from “Sam's Mac!” go to ~/Sync

            This server’s device ID, to paste into SyncBar:

              \(FakeServer.id)


            """)
        #expect(await server.remove().error == nil)
        let rest = try server.inventory()
        #expect(rest == [])
    }

    private func leaveCopy(_ name: String, id: String, isEncrypted: Bool = false, on server: FakeServer) throws {
        try server.add("Sync/\(name)/.stfolder/syncthing-folder-abc123.txt", "# This directory is a Syncthing folder marker.\n# Do not delete.\n\nfolderID: \(id)\ncreated: 2026-12-25T08:44:08Z\n")
        if isEncrypted { try server.add("Sync/\(name)/.stfolder/syncthing-encryption_password_token", "{}") }
    }

    @Test func continuesCopiesFromAnEarlierSetup() async throws {
        let server = try FakeServer()
        try leaveCopy("My Notes", id: "abcde-fghij", on: server)
        try leaveCopy("Vault", id: "vault", isEncrypted: true, on: server)
        try server.add("Sync/Other/file.txt", "no marker, so nobody knows what this is")
        let setup = await server.setUp()

        #expect(setup.error == nil)
        #expect(setup.details.last == "Folders from “Test Mac” go to ~/Sync, together with the ones that are already there")
        #expect(setup.warnings == ["“~/Sync/Vault” has an encrypted copy from an earlier setup. It can’t be continued: if you share the folder again, a new copy goes next to it."])
        #expect(try server.settings("config folders list") == "abcde-fghij")
        #expect(try server.settings("config folders abcde-fghij path get") == server.homePath + "/Sync/My Notes")
        #expect(try server.settings("config folders abcde-fghij label get") == "My Notes")
        #expect(try server.settings("config folders abcde-fghij value get") == "1")

        // They're in the settings now, so there's nothing left to do.
        let again = await server.setUp()
        #expect(again.details.last == "Folders from “Test Mac” go to ~/Sync")
        #expect(try server.settings("config folders list") == "abcde-fghij")

        // Removing the setup leaves every file alone.
        #expect(await server.remove().error == nil)
        #expect(server.exists("Sync/My Notes/.stfolder/syncthing-folder-abc123.txt") && server.exists("Sync/Other/file.txt"))
    }

    @Test func pointsOutReadableFilesOnAnUntrustedServer() async throws {
        let server = try FakeServer()
        try leaveCopy("My Notes", id: "abcde-fghij", on: server)
        let setup = await server.setUp(server.request(isUntrusted: true))
        #expect(setup.error == nil)
        #expect(setup.warnings == ["“~/Sync/My Notes” has files from an earlier setup that aren’t encrypted. They stay readable until you delete them there."])
        #expect(try server.settings("config folders list") == "")
    }

    // MARK: Difficult servers

    @Test func sendsTheDownloadWhenTheServerIsOffline() async throws {
        let server = try FakeServer()
        try server.set("offline")
        let setup = await server.setUp()
        #expect(setup.error == nil)
        #expect(setup.details == Self.details)
        #expect(setup.log.contains("Downloading Syncthing v9.1.0 on this Mac instead."))
        #expect(setup.result?.installedSyncthing == true)
    }

    @Test func refusesAManipulatedDownload() async throws {
        let server = try FakeServer()
        var release = server.release
        release.assets["linux-amd64"]?.sha256 = String(repeating: "0", count: 64)
        var setup = ServerSetup(knownRelease: release)
        setup.ssh = server.ssh
        #expect(await FakeServer.Outcome(setup.run(server.request())).error == .checksumMismatch)
        let traces = try server.inventory()
        #expect(traces == [])
    }

    @Test func explainsWhyTheServiceDoesNotStart() async throws {
        let server = try FakeServer()
        try server.set("broken")
        #expect(await server.setUp().error == .serviceFailed(#"ERR Failed to start API (error="listen tcp 127.0.0.1:8384: bind: address already in use")"#))
        // If only systemd has something to say, then that's better than nothing.
        try server.set("log", "syncthing.service: Failed to execute /x/syncthing: Permission denied\nsyncthing.service: Failed with result 'exit-code'.\n")
        #expect(await server.setUp().error == .serviceFailed("syncthing.service: Failed to execute /x/syncthing: Permission denied"))

        // Once that's fixed, it carries on where it stopped.
        try server.unset("broken")
        let again = await server.setUp()
        #expect(again.error == nil)
        #expect(again.details.contains("Syncthing 9.1.0 is already installed"))
        #expect(await server.remove().error == nil)
        let rest = try server.inventory()
        #expect(rest == [])
    }

    @Test func saysSoWhenSyncingWillStopAtLogout() async throws {
        let server = try FakeServer()
        try server.set("no-linger")
        let setup = await server.setUp()
        #expect(setup.error == nil)
        #expect(setup.warnings == ["Syncing stops whenever “tester” isn’t logged in to the server. To keep it running, enter this on the server once: sudo loginctl enable-linger tester"])
    }

    @Test(arguments: [nil, "# mine\n0 3 * * * backup 100\\%\n"])
    func usesCronWithoutSystemd(_ table: String?) async throws {
        let server = try FakeServer()
        try server.set("no-systemd")
        if let table { try server.set("crontab", table) }
        let setup = await server.setUp()
        #expect(setup.error == nil)
        #expect(setup.details.contains("Runs in the background"))
        let home = server.homePath
        #expect(server.state("crontab") == (table ?? "")
            + "@reboot '\(home)/.local/bin/syncthing' serve --no-browser --logfile=default '--home=\(home)/.local/state/syncthing' >/dev/null 2>&1 # Added by SyncBar\n")

        #expect(await server.remove().error == nil)
        #expect(server.state("crontab") == table)
        let rest = try server.inventory()
        #expect(rest == [])
    }

    /// The first attempt got as far as creating the configuration, but not as far as starting it.
    @Test func triesAgainWithTheSameFolder() async throws {
        let server = try FakeServer()
        try server.set("no-systemd")
        try server.set("broken")
        #expect(await server.setUp().error == .serviceFailed("It stopped, or didn’t answer in time."))
        let table = try #require(server.state("crontab"))
        #expect(table.contains("--home=\(server.homePath)/.local/state/syncthing"))

        try server.unset("broken")
        #expect(await server.setUp().error == nil)
        #expect(server.state("crontab") == table)
        #expect(await server.remove().error == nil)
        let rest = try server.inventory()
        #expect(rest == [])
    }

    /// The table can only be written as a whole. What isn't known would be lost.
    @Test func leavesCronAloneIfItCannotReadIt() async throws {
        let server = try FakeServer()
        try server.set("no-systemd")
        try server.set("crontab", "0 3 * * * backup\n")
        try server.set("unreadable-crontab")
        let setup = await server.setUp()
        #expect(setup.error == nil && setup.warnings.count == 1)
        #expect(server.state("crontab") == "0 3 * * * backup\n")
        #expect(await server.remove().error == nil)
        #expect(server.state("crontab") == "0 3 * * * backup\n")
    }

    @Test func setsUpAMac() async throws {
        let server = try FakeServer(shell: "/bin/sh", system: "Darwin", machine: "arm64")
        let setup = await server.setUp()
        #expect(setup.error == nil)
        #expect(setup.details.contains("Runs in the background whenever “tester” is logged in"))
        let agent = URL(filePath: server.homePath + "/Library/LaunchAgents/net.syncthing.syncthing.plist")
        let plist = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: agent), format: nil) as? [String: Any])
        #expect((plist["ProgramArguments"] as? [String])?.first == server.homePath + "/.local/bin/syncthing")

        #expect(await server.remove().error == nil)
        let rest = try server.inventory()
        #expect(rest == [])
    }

    @Test func refusesAMacProgramSignedBySomebodyElse() async throws {
        let server = try FakeServer(shell: "/bin/sh", system: "Darwin", machine: "arm64")
        try server.set("unsigned")
        #expect(await server.setUp().error == .checksumMismatch)
        let traces = try server.inventory()
        #expect(traces == [])
    }

    @Test func pointsOutAFirewall() async throws {
        let server = try FakeServer()
        try server.set("route", "user tester\nhostname testbox.invalid\nport 22\n")
        let setup = await server.setUp()
        #expect(setup.error == nil)
        #expect(setup.warnings == [ServerRoute.firewallAdvice(tcp: 22001, quic: 22002, firewall: "", isRoot: false)])
        #expect(setup.result?.addresses == ["tcp://testbox.invalid:22001", "quic://testbox.invalid:22002", "dynamic"])
    }

    @Test func doesNotEvenStartIfTheFolderIsImpossible() async throws {
        let server = try FakeServer()
        #expect(await server.setUp(server.request(base: "/System/Sync")).error
            == .failed(step: .connect, message: "“tester” isn’t allowed to create “/System/Sync” on the server. Choose a folder inside the home folder, such as ~/Sync."))
        let traces = try server.inventory()
        #expect(traces == [])
    }

    @Test(arguments: [("FreeBSD", "amd64", "FreeBSD"), ("Linux", "s390x", "Linux with a s390x processor")])
    func saysWhatItCannotDo(_ system: String, _ machine: String, _ description: String) async throws {
        let server = try FakeServer(system: system, machine: machine)
        #expect(await server.setUp().error == .unsupportedSystem(description))
    }

    // MARK: Connection

    @Test func passesOnWhySSHFailed() async throws {
        let server = try FakeServer()
        try server.set("refuse", "agent@testbox: Permission denied (publickey).\n")
        let setup = await server.setUp()
        #expect(setup.error == .loginFailed)
        #expect(setup.events == [.began(.connect), .log("agent@testbox: Permission denied (publickey).")])
    }

    /// The askpass program ends ssh when somebody presses "Cancel".
    @Test func turningDownAQuestionIsNotAnError() async throws {
        let server = try FakeServer()
        try server.set("turned-down")
        #expect(await server.setUp().error == .cancelled)
        #expect(await server.remove().error == .cancelled)
        var daemon = RemoteDaemon(askPassHelper: nil)
        daemon.ssh = server.ssh
        await #expect(throws: ServerSetupError.cancelled) { try await daemon.withClient(for: server.target, mayAsk: true) { _ in } }
    }

    @Test func explainsAnAccountWithoutAShell() async throws {
        let server = try FakeServer(shell: "/usr/bin/true")
        try server.set("greeting", "This account is currently not available.\n")
        #expect(await server.setUp().error
            == .failed(step: .connect, message: "The login worked, but the server doesn’t let this account run commands. It says: This account is currently not available."))
    }

    @Test func onlyAsksIfThereIsAWayTo() async throws {
        let server = try FakeServer()
        try server.set("refuse", "Permission denied")
        var request = server.request()
        request.target = SSHTarget(destination: "me@\(server.target.destination):2222")

        _ = await server.setUp(request)
        var arguments = try #require(server.state("arguments")).split(separator: "\n").map(String.init)
        #expect(arguments.contains("BatchMode=yes"))
        #expect(Array(arguments.suffix(5)) == ["-p", "2222", "--", "me@\(server.target.destination)", "sh -s"])
        #expect(server.state("environment")?.contains("ASKPASS") == false)

        let helper = URL(filePath: "/Applications/Sync Bar.app/Contents/MacOS/SyncBar")
        _ = await FakeServer.Outcome(server.setup(askPassHelper: helper).run(request))
        arguments = try #require(server.state("arguments")).split(separator: "\n").map(String.init)
        #expect(arguments.contains("BatchMode=no"))
        #expect(arguments.contains("StrictHostKeyChecking=ask"))
        let environment = try #require(server.state("environment")).split(separator: "\n")
        #expect(environment.contains("SSH_ASKPASS=/Applications/Sync Bar.app/Contents/MacOS/SyncBar"))
        #expect(environment.contains("SSH_ASKPASS_REQUIRE=force"))
        let notes = try #require(environment.first { $0.hasPrefix("SYNCBAR_ASKPASS=/") })
        #expect(!FileManager.default.fileExists(atPath: String(notes.dropFirst(16))), "nothing is left behind")
    }

    @Test func cancellingEndsSSH() async throws {
        let server = try FakeServer()
        try server.set("slow")
        for try await event in server.setup().run(server.request()) where event == .began(.install) { break }
        let process = try #require(server.state("pid").flatMap { pid_t($0.trimmingCharacters(in: .newlines)) })
        #expect(try await server.eventually { kill(process, 0) != 0 }, "ssh is still running")
    }

    @Test func aCancelledTaskGetsAClearError() async throws {
        let server = try FakeServer()
        try server.set("slow")
        let task = Task { () -> ServerSetupError? in
            var conversation = Conversation(target: server.target) { _ in }
            do throws(ServerSetupError) {
                _ = try await conversation.run(.setUp(server.request()), with: server.ssh) { server.release }
                return nil
            } catch { return error }
        }
        #expect(try await server.eventually { server.state("pid") != nil })
        task.cancel()
        #expect(await task.value == .cancelled)
    }

    /// The other end of a cancelled setup or a broken connection: nobody is listening any more.
    @Test func theServerStopsAndCleansUpWhenTheConnectionIsLost() async throws {
        let server = try FakeServer()
        try server.set("slow")
        try server.set("hang-up-after", "4")
        #expect(await server.setUp().error
            == .failed(step: .install, message: "The connection to the server was lost. Try again: the setup continues where it stopped."))
        let traces = try server.inventory()
        #expect(traces == [])
    }
}

/// What `remove` takes back, and what it leaves alone.
@Suite(.serialized) struct RemovalFlowTests {
    @Test func removesEverythingButTheFiles() async throws {
        let server = try FakeServer()
        #expect(await server.setUp().error == nil)
        try server.add("Sync/Photos/a.txt", "precious")

        let removal = await server.remove()
        #expect(removal.error == nil)
        #expect(removal.steps == [
            .began(.connect), .finished(.connect, detail: "Linux, x86-64"),
            .began(.start), .finished(.start, detail: "Stopped Syncthing"),
            .began(.configure), .finished(.configure, detail: "Removed the service and the settings that came with it"),
            .began(.install), .finished(.install, detail: "Removed Syncthing. The files in ~/Sync are still there"),
        ])
        let rest = try server.inventory().map { $0.split(separator: " ").last }
        #expect(rest == ["./Sync", "./Sync/Photos", "./Sync/Photos/a.txt"])
        #expect(server.state("linger") == nil)
        #expect(server.state("enabled") == nil)

        let again = await server.remove()
        #expect(again.error == nil)
        #expect(again.warnings == ["SyncBar hasn’t set up anything on this server, so there’s nothing to remove."])
    }

    @Test func leavesLingeringOnIfItWasOnBefore() async throws {
        let server = try FakeServer()
        try server.set("linger")
        #expect(await server.setUp().error == nil)
        #expect(await server.remove().error == nil)
        #expect(server.state("linger") != nil)
    }

    @Test func keepsWorkingForOtherMacs() async throws {
        let server = try FakeServer()
        #expect(await server.setUp().error == nil)
        #expect(await server.setUp(server.request(name: "Other", mac: FakeServer.otherMac)).error == nil)

        let removal = await server.remove(FakeServer.mac)
        #expect(removal.error == nil)
        #expect(removal.details.last == "The server doesn’t sync with this Mac any more")
        #expect(try server.settings("config devices list").split(separator: "\n").map(String.init) == [FakeServer.otherMac.rawValue, FakeServer.id.rawValue])
        #expect(server.exists(".local/bin/syncthing"))

        #expect(await server.remove(FakeServer.otherMac).error == nil)
        let rest = try server.inventory()
        #expect(rest == [])
    }

    /// The owner of the server had added the other Mac by hand. Setting up the server from there then changes only what
    /// it isn't allowed to do yet, or nothing at all.
    @Test(arguments: [false, true])
    func keepsWorkingForAMacThatWasThereBefore(hadRights: Bool) async throws {
        let server = try FakeServer(), other = FakeServer.otherMac
        #expect(await server.setUp().error == nil)
        _ = try server.settings("config devices add --device-id=\(other) --name=Other")
        for right in ["introducer", "auto-accept-folders"] { _ = try server.settings("config devices \(other) \(right) set \(hadRights)") }
        #expect(await server.setUp(server.request(name: "Other", mac: other)).error == nil)

        let removal = await server.remove(FakeServer.mac)
        #expect(removal.error == nil)
        #expect(removal.details.last == "The server doesn’t sync with this Mac any more")
        #expect(server.exists(".local/state/syncthing/index-v2/running") && server.exists(".local/bin/syncthing"))
        #expect(try server.settings("config devices list").split(separator: "\n").map(String.init) == [other.rawValue, FakeServer.id.rawValue])
        #expect(try server.settings("config devices \(other) auto-accept-folders get") == "true")

        #expect(await server.remove(other).error == nil)
        let rest = try server.inventory()
        #expect(rest == [])
    }

    /// The same, but in a Syncthing that SyncBar only started.
    @Test func leavesTheOwnersServiceOnForOtherMacs() async throws {
        let server = try FakeServer(), config = ".config/syncthing"
        try server.installOwnSyncthing()
        for right in ["introducer", "auto-accept-folders"] {
            if right == "introducer" { _ = try server.settings("config devices add --device-id=\(FakeServer.otherMac) --name=Other", config: config) }
            _ = try server.settings("config devices \(FakeServer.otherMac) \(right) set true", config: config)
        }
        try server.stopSyncthing()
        try server.add(".config/systemd/user/syncthing.service", "ExecStart=\(server.homePath)/bin/syncthing serve --home=\(server.homePath)/\(config)\n")
        #expect(await server.setUp(server.request(name: "Other", mac: FakeServer.otherMac)).error == nil)
        #expect(await server.setUp().error == nil)

        #expect(await server.remove(FakeServer.mac).error == nil)
        #expect(server.exists(config + "/index-v2/running") && server.state("enabled") != nil)
        #expect(try server.settings("config defaults folder path get", config: config) == server.homePath + "/Sync")
        #expect(await server.remove(FakeServer.otherMac).error == nil)
        #expect(!server.exists(config + "/index-v2/running") && server.state("enabled") == nil)
    }

    /// The server was reinstalled and set up again. The old entry in the app then leads to the new Syncthing.
    @Test(arguments: [true, false])
    func leavesAnotherSyncthingAlone(isRunning: Bool) async throws {
        let server = try FakeServer()
        #expect(await server.setUp().error == nil)
        if !isRunning { try server.stopSyncthing() }
        let before = try server.inventory()
        let removal = await server.remove(FakeServer.mac, expecting: FakeServer.otherMac)
        #expect(removal.error == .failed(step: .connect, message: "The Syncthing on this server isn’t the one you’re removing. It has been set up again since then, so nothing was changed there. Remove the server from this Mac only."))
        let after = try server.inventory()
        #expect(after == before)
        #expect(await server.remove(FakeServer.mac, expecting: FakeServer.id).error == nil)
        let rest = try server.inventory()
        #expect(rest == [])
    }

    // MARK: What was there before

    /// A setup failed, and then the owner made one of their own in the same place.
    @Test func neverClaimsASyncthingThatCameLater() async throws {
        let server = try FakeServer()
        try server.set("no-generate")
        #expect(await server.setUp().error == .failed(step: .configure, message: "Syncthing couldn’t create its configuration in “~/.local/state/syncthing”."))
        try server.unset("no-generate")
        try server.installOwnSyncthing(config: ".local/state/syncthing")
        #expect(await server.setUp().error == nil)
        #expect(await server.remove().error == nil)
        #expect(server.exists(".local/state/syncthing/key.pem") && server.exists(".local/state/syncthing/index-v2/running"))
    }

    @Test func usesAnExistingSyncthingAndLeavesItAsItWas() async throws {
        let server = try FakeServer()
        try server.installOwnSyncthing()
        try server.add("Own/a.txt", "mine")
        _ = try server.settings("config defaults folder path set '\(server.homePath)/Own'", config: ".config/syncthing")
        let before = try server.inventory()

        let setup = await server.setUp()
        #expect(setup.error == nil)
        #expect(setup.result?.installedSyncthing == false)
        #expect(setup.result?.baseDirectory == "~/Own")
        #expect(setup.warnings == ["New folders already go to “~/Own” on this server, so that’s where they’ll be kept, not in “~/Sync”."])
        #expect(!server.exists(".local/bin/syncthing"))
        #expect(!server.exists("Sync"))
        #expect(server.state("systemctl.log")?.contains("enable") != true)

        let removal = await server.remove()
        #expect(removal.error == nil)
        #expect(removal.details.last == "Everything SyncBar added is gone")
        #expect(server.exists(".config/syncthing/index-v2/running"), "It has to keep running")
        let after = try server.inventory()
        #expect(after == before)
    }

    /// What was changed in its settings can only be taken back while it runs. Until then, the list of that is kept.
    @Test func forgetsNothingWhileTheOwnersSyncthingIsStopped() async throws {
        let server = try FakeServer()
        try server.installOwnSyncthing()
        let before = try server.inventory()
        #expect(await server.setUp().error == nil)
        try server.stopSyncthing()

        let after = try server.inventory()
        #expect(await server.remove(FakeServer.mac).error
            == .failed(step: .pair, message: "Syncthing isn’t running on the server, so this Mac can’t be taken off its list of devices. Start it there, then try again."))
        #expect(try server.inventory() == after)

        try server.startOwnSyncthing()
        #expect(await server.remove(FakeServer.mac).error == nil)
        #expect(try server.inventory() == before)
    }

    @Test func removesItsTracesIfTheOwnersSyncthingIsGone() async throws {
        let server = try FakeServer()
        try server.installOwnSyncthing()
        #expect(await server.setUp().error == nil)
        try server.stopSyncthing()
        try FakeServer.run("rm -r '\(server.homePath)/.config' '\(server.homePath)/bin'")
        #expect(await server.remove(FakeServer.mac).error == nil)
        let rest = try server.inventory()
        #expect(rest == [])
    }

    /// The Mac was an introducer before. Whoever it introduced then has nothing to do with SyncBar.
    @Test(arguments: [true, false])
    func onlyRemovesWhomTheMacIntroducedWithItsHelp(wasIntroducer: Bool) async throws {
        let server = try FakeServer(), config = ".config/syncthing", friend = FakeServer.otherMac
        try server.installOwnSyncthing()
        _ = try server.settings("config devices add --device-id=\(FakeServer.mac) --name='Test Mac'", config: config)
        _ = try server.settings("config devices \(FakeServer.mac) introducer set \(wasIntroducer)", config: config)
        #expect(await server.setUp().error == nil)
        _ = try server.settings("config devices add --device-id=\(friend) --name=Friend", config: config)
        _ = try server.settings("config devices \(friend) introduced-by set \(FakeServer.mac)", config: config)

        #expect(await server.remove().error == nil)
        #expect(try server.settings("config devices list", config: config).contains(friend.rawValue) == wasIntroducer)
        #expect(try server.settings("config devices \(FakeServer.mac) auto-accept-folders get", config: config) == "false")
    }

    @Test func removesAMacWithoutAName() async throws {
        let server = try FakeServer()
        try server.installOwnSyncthing()
        #expect(await server.setUp().error == nil)
        _ = try server.settings("config devices \(FakeServer.mac) name set ''", config: ".config/syncthing")
        #expect(await server.remove().error == nil)
        #expect(try server.settings("config devices list", config: ".config/syncthing") == FakeServer.id.rawValue)
    }

    @Test func onlyTakesBackTheRightsItGave() async throws {
        let server = try FakeServer()
        try server.installOwnSyncthing()
        let config = ".config/syncthing"
        _ = try server.settings("config devices add --device-id=\(FakeServer.mac) --name='Test Mac'", config: config)
        for right in ["introducer", "auto-accept-folders"] { _ = try server.settings("config devices \(FakeServer.mac) \(right) set false", config: config) }
        let before = try server.inventory()

        #expect(await server.setUp().error == nil)
        #expect(try server.settings("config devices \(FakeServer.mac) introducer get", config: config) == "true")
        #expect(try server.settings("config defaults folder path get", config: config) == server.homePath + "/Sync")

        #expect(await server.remove().error == nil)
        let after = try server.inventory()
        #expect(after == before)
    }

    @Test func leavesAnOldSyncthingAlone() async throws {
        let server = try FakeServer()
        try server.add(".local/bin/syncthing", "#!/bin/sh\necho 'syncthing v1.20.4 \"Fermium Flea\"'\n", executable: true)
        let before = try server.inventory()
        #expect(await server.setUp().error == .failed(
            step: .install, message: "The server has Syncthing 1.20.4, which is too old to be set up from here. Update it to 1.27 or later, then try again."))
        let after = try server.inventory()
        #expect(after == before)
    }

    @Test func usesTheOwnersServiceAndOnlySwitchesItOn() async throws {
        let server = try FakeServer()
        let unit = "# mine\nExecStart=\(server.homePath)/.local/bin/syncthing serve --home=\(server.homePath)/.local/state/syncthing\n"
        try server.add(".config/systemd/user/syncthing.service", unit)
        #expect(await server.setUp().error == nil)
        #expect(server.text(".config/systemd/user/syncthing.service") == unit)
        #expect(server.state("enabled") != nil)

        #expect(await server.remove().error == nil)
        #expect(server.text(".config/systemd/user/syncthing.service") == unit)
        #expect(server.state("enabled") == nil)
    }
}
