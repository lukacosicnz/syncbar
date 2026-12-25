import Foundation
import Testing
@testable import ServerSetup

@Suite struct RemoteScriptTests {
    private static let request = ServerSetupRequest(target: SSHTarget(destination: "root@example.com", port: 2222), macID: FakeServer.mac, macName: "Sam’s Mac")
    private static let scripts = [
        RemoteScript(action: .setUp(request), mark: "mark"), RemoteScript(action: .setUp(request)),
        RemoteScript(action: .remove(nil), mark: "mark"), RemoteScript(action: .remove(FakeServer.mac), mark: "mark"),
        RemoteScript(action: .showConfiguration, mark: "mark"), RemoteScript(action: .watchHealth, mark: "mark"),
    ].map(\.text)

    /// Runs a shell and returns what it printed and its exit status.
    private func run(_ shell: [String], input: String) throws -> (output: String, status: Int32) {
        let process = Process()
        let (stdin, stdout) = (Pipe(), Pipe())
        process.executableURL = URL(filePath: shell[0])
        process.arguments = Array(shell.dropFirst())
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stdout
        try process.run()
        try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        let output = try stdout.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return (String(decoding: output, as: UTF8.self), process.terminationStatus)
    }

    @Test(arguments: [["/bin/dash", "-n"], ["/bin/bash", "-n"], ["/bin/bash", "--posix", "-n"], ["/bin/ksh", "-n"], ["/bin/sh", "-n"]])
    func everyShellCanReadIt(_ shell: [String]) throws {
        for script in Self.scripts {
            let result = try run(shell, input: script)
            #expect(result.output == "")
            #expect(result.status == 0)
        }
    }

    @Test func survivesATerminal() {
        for line in Self.scripts.joined().split(separator: "\n") {
            // Tabs complete file names, and terminals cut lines off after 1024 bytes.
            #expect(!line.contains("\t"))
            #expect(line.utf8.count < 500, "\(line)")
        }
        // Whatever follows the last line would end up in front of the download.
        #expect(Self.scripts.allSatisfy { $0.hasSuffix("; exit\n") })
    }

    // MARK: Single functions

    /// Calls functions of the script instead of running it from start to end.
    private func call(_ commands: String, in folder: URL, _ shell: String = "/bin/dash") throws -> String {
        let functions = (RemoteScript.shared + "\n" + RemoteScript.setup).replacing("/proc/", with: folder.path(percentEncoded: false) + "/proc/")
        return try run([shell, "-s"], input: "MARK=''\n\(functions)\nHOME=.\n\(commands)\n".replacing("$HOME/.local/state", with: folder.path(percentEncoded: false))).output
    }

    private func withFolder<T>(_ files: [String: String], _ body: (URL) throws -> T) throws -> T {
        let folder = FileManager.default.temporaryDirectory.appending(path: "RemoteScriptTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, content) in files {
            let file = folder.appending(path: name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: file)
        }
        return try body(folder)
    }

    /// A full disk must not cost the list of what has to be removed.
    @Test(arguments: ["return 2", "return 0", "echo '# What'; return 2"])
    func keepsTheManifestIfItCannotBeRewritten(_ failure: String) throws {
        let manifest = "# What\ndevice=A\nmac=A\n"
        try withFolder(["syncbar/manifest": manifest]) { folder in
            let file = folder.appending(path: "syncbar/manifest")
            _ = try call("grep() { \(failure); }; forget device=A", in: folder)
            #expect(try String(contentsOf: file, encoding: .utf8) == manifest)
            _ = try call("forget device=A", in: folder)
            #expect(try String(contentsOf: file, encoding: .utf8) == "# What\nmac=A\n")
            #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path(percentEncoded: false)) == ["manifest"])
        }
    }

    @Test(arguments: [
        (["default"], "22000", "22000"), (["tcp://0.0.0.0:22001", "quic://0.0.0.0:22002"], "22001", "22002"), (["tcp4://:22001", "tcp6://[::]:22003"], "22001", ""),
        // Without a port it's the usual one, and 0 stands for any.
        (["tcp://[2001:db8::1]", "quic://192.0.2.1"], "22000", "22000"), (["tcp://:0", "quic://[::1]:0"], "", ""), (["tcp://[2001:db8::1]:5"], "5", ""),
        (["dynamic+https://relays.syncthing.net/endpoint"], "", ""),
    ])
    func findsThePorts(_ addresses: [String], tcp: String, quic: String) throws {
        let list = addresses.map { "    <listenAddress>\($0)</listenAddress>\n" }.joined()
        try withFolder(["config.xml": list]) { folder in
            for shell in ["/bin/dash", "/bin/bash", "/bin/ksh"] {
                let output = try call("CONFIG='\(folder.path(percentEncoded: false))'; echo \"$(listens_on tcp) $(listens_on quic)\"", in: folder, shell)
                #expect(output == "\(tcp) \(quic)\n")
            }
        }
    }

    /// The `pgrep` of BusyBox knows no accounts and refuses to look for those of one.
    @Test func findsTheRunningProgramOfThisAccount() throws {
        let files = ["proc/7/status": "Name:\tsyncthing\nUid:\t100\t100\t100\t100\n", "proc/8/status": "Name:\tsyncthing\nUid:\t1000\t1000\t1000\t1000\nGid:\t100\n"]
        try withFolder(files) { folder in
            for id in [7, 8] { try FileManager.default.createSymbolicLink(atPath: folder.appending(path: "proc/\(id)/exe").path(percentEncoded: false), withDestinationPath: "/opt/\(id)/syncthing") }
            let busybox = "pgrep() { [ \"$*\" = '-x syncthing' ] || return 1; echo 7; echo 8; }"
            for shell in ["/bin/dash", "/bin/bash", "/bin/ksh"] {
                #expect(try call("OS=Linux; \(busybox); for USER_ID in 100 1000 10; do running_program; done", in: folder, shell) == "/opt/7/syncthing\n/opt/8/syncthing\n")
            }
            let mac = "pgrep() { [ \"$1$2\" = -u501 ] && echo 9; }; ps() { for last; do :; done; [ \"$last\" = 9 ] && echo '/Users/sam/Application Support/syncthing'; }"
            #expect(try call("OS=Darwin; \(mac); for USER_ID in 501 502; do running_program; done", in: folder) == "/Users/sam/Application Support/syncthing\n")
        }
    }

    /// These really go through a shell, so what they'd run if the quoting were wrong has to be harmless.
    @Test(arguments: [
        #"Sam's "Mac" $(id)"#, "`id`; echo oops", "x' ; echo oops '", "$HOME ${HOME} $(($(id -u)))", #"back\slash \n \'"#, "'", "''", "a'b'c", "50% off!", "* ? [a-z] ~",
        "ü 日本 👩‍💻", "#x", "", "two\nlines", "\ttab",
    ])
    func quotesAnything(_ text: String) throws {
        for shell in ["/bin/dash", "/bin/bash", "/bin/ksh"] {
            #expect(try run([shell, "-s"], input: "x=\(text.shellQuoted)\nprintf '%s' \"$x\"\nexit\n").output == text)
        }
    }

    @Test(arguments: [
        ("Sam's \"Mac\" $(id)", "Sam's \"Mac\" $(id)"), (" two\nlines\t\u{0} ", "two lines"), ("--name", "name"), ("", "Mac"), ("- -", "Mac"), ("👩‍💻 Mac", "👩‍💻 Mac"),
        (String(repeating: "x", count: 300), String(repeating: "x", count: 80)),
    ])
    func tidiesNames(_ name: String, _ expected: String) {
        #expect(RemoteScript.deviceName(name) == expected)
    }

    @Test(arguments: [("~/Sync/", "~/Sync"), ("/", "/"), ("  ", "~/Sync"), ("/srv/my data\n", "/srv/my data")])
    func tidiesFolders(_ path: String, _ expected: String) {
        #expect(RemoteScript.folder(path) == expected)
    }

    @Test func fillsInTheRequest() {
        var request = Self.request
        request.macName = "Sam's Mac"
        let text = RemoteScript(action: .setUp(request)).text
        #expect(text.contains("MAC_ID='\(FakeServer.mac)'\nMAC_NAME='Sam'\\''s Mac'\nBASE_DIR='~/Sync'\nMEET_OTHERS='yes'\nUNTRUSTED=''\nMARK=''\n"))
        for (platform, asset) in LinuxRelease.bundled.assets {
            #expect(text.contains("    \(platform))\n      ASSET_URL='\(asset.url)'\n      ASSET_SHA256='\(asset.sha256)'\n      ASSET_SIZE=\(asset.size) ;;\n"))
        }
        request.meetsOtherServers = false
        request.isUntrusted = true
        #expect(RemoteScript(action: .setUp(request)).text.contains("MEET_OTHERS=''\nUNTRUSTED='yes'\n"))
    }

    @Test func offersTheSameScriptForTheTerminal() throws {
        let commands = ServerSetup().manualCommands(for: Self.request)
        #expect(commands.hasPrefix("ssh -p 2222 root@example.com 'sh -s' <<'SYNCBAR'\n# "))
        #expect(commands.hasSuffix("; exit\nSYNCBAR\n"))
        #expect(commands.contains(RemoteScript(action: .setUp(Self.request)).text))
        #expect(commands.components(separatedBy: "\nSYNCBAR\n").count == 2)

        // The variant for people who are already logged in. Only checked, not run.
        let local = "sh <<'SYNCBAR'\n" + commands.split(separator: "\n", omittingEmptySubsequences: false).dropFirst().joined(separator: "\n")
        for shell in ["/bin/dash", "/bin/bash", "/bin/zsh"] {
            #expect(try run([shell, "-n"], input: local).output == "")
        }
    }

    @Test func neverLetsAServerNamePassForAnOption() {
        var request = Self.request
        request.target = SSHTarget(destination: "-oProxyCommand=id")
        #expect(ServerSetup().manualCommands(for: request).hasPrefix("ssh -- '-oProxyCommand=id' 'sh -s' <<'SYNCBAR'\n"))
        request.target = SSHTarget(destination: "it's odd")
        #expect(ServerSetup().manualCommands(for: request).hasPrefix(#"ssh -- 'it'\''s odd' 'sh -s' <<'SYNCBAR'"#))
        request.target = SSHTarget(destination: "büro")
        #expect(ServerSetup().manualCommands(for: request).hasPrefix("ssh 'büro' 'sh -s' <<'SYNCBAR'\n"))
    }
}
