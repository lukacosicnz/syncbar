import CryptoKit
import Foundation
import SyncthingKit
@testable import ServerSetup

/// A "server" on this Mac, for running the real script from start to end without a network.
///
/// A real shell executes the script in a throwaway home folder. Whatever would change the system, or
/// doesn't exist on a Mac, is a stand-in from `FakeTools`: `ssh` itself, `systemctl`, `crontab`, `curl`,
/// and a Syncthing that only knows the commands the script uses. They look for files in the folder
/// `state` to decide how to behave, see `set`.
final class FakeServer: Sendable {
    static let mac = DeviceID(trusted: "MITNKHL-BCM2FTB-WXW4FDD-NG3UM47-CD2M5BX-YA3HIZY-HQIUZOC-UG42OAS")
    static let otherMac = DeviceID(trusted: "CLV65TA-PYDGGLZ-BRDZTLS-7HNV3XI-EUNPCL4-7Y22BTZ-GUBL2NC-XEQ2SAR")
    static let id = DeviceID(trusted: "N25L3X7-TTOZDR4-3FJ3XD6-EY4HAD5-ESM5ZRE-H6ISC3D-WISSYF5-OPLTEQY")
    private let tools: FakeTools
    private let root: URL
    let target: SSHTarget
    let release: LinuxRelease
    var homePath: String { root.appending(path: "home").path(percentEncoded: false) }

    init(shell: String = "/bin/dash", system: String = "Linux", machine: String = "x86_64") throws {
        tools = try FakeTools.shared.get()
        // The stand-in for ssh finds the server by its name.
        let name = "box-" + UUID().uuidString.prefix(8).lowercased()
        root = tools.folder.deletingLastPathComponent().appending(path: name)
        target = SSHTarget(destination: name)
        release = system == "Darwin" ? tools.macRelease : tools.linuxRelease
        for folder in ["home", "state"] {
            try FileManager.default.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true)
        }
        try set("shell", shell)
        try set("system", system)
        try set("machine", machine)
    }

    deinit {
        try? stopSyncthing()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Setting up and removing

    struct Outcome {
        var events: [ServerSetupEvent] = []
        var error: ServerSetupError?
        var result: ServerSetupResult? { events.compactMap { if case .completed(let result) = $0 { result } else { nil } }.first }
        var warnings: [String] { events.compactMap { if case .warning(let text) = $0 { text } else { nil } } }
        var log: [String] { events.compactMap { if case .log(let text) = $0 { text } else { nil } } }
        var steps: [ServerSetupEvent] { events.filter { switch $0 { case .began, .finished: true; default: false } } }
        /// What each completed step said, in order.
        var details: [String] { events.compactMap { if case .finished(_, let detail) = $0 { detail } else { nil } } }

        init(_ stream: AsyncThrowingStream<ServerSetupEvent, any Error>) async {
            do {
                for try await event in stream { events.append(event) }
            } catch {
                self.error = error as? ServerSetupError
            }
        }
    }

    func setup(askPassHelper: URL? = nil) -> ServerSetup {
        var setup = ServerSetup(askPassHelper: askPassHelper, knownRelease: release)
        setup.ssh.executable = tools.ssh
        return setup
    }

    func request(name: String = "Test Mac", mac: DeviceID = mac, base: String = "~/Sync", isUntrusted: Bool = false, meetsOtherServers: Bool = true) -> ServerSetupRequest {
        ServerSetupRequest(target: target, macID: mac, macName: name, baseDirectory: base, isUntrusted: isUntrusted, meetsOtherServers: meetsOtherServers)
    }

    func setUp(_ request: ServerSetupRequest? = nil) async -> Outcome {
        defer { withExtendedLifetime(self) {} }
        return await Outcome(setup().run(request ?? self.request()))
    }

    func remove(_ mac: DeviceID? = nil, expecting id: DeviceID? = nil) async -> Outcome {
        defer { withExtendedLifetime(self) {} }
        return await Outcome(setup().remove(mac, from: target, expecting: id))
    }

    /// Does what somebody does who pastes the commands into Terminal, and returns what they see.
    func paste(_ commands: String, into shell: String) throws -> String {
        let file = root.appending(path: "commands")
        try Data(commands.utf8).write(to: file)
        return try Self.run("PATH='\(tools.folder.path(percentEncoded: false))':/usr/bin:/bin \(shell) '\(file.path(percentEncoded: false))' 2>&1")
    }

    /// For `RemoteDaemon`, which leaves the choice of helper to its caller.
    var ssh: SSHClient { SSHClient(executable: tools.ssh) }

    // MARK: Looking around

    /// Gives the stand-ins something to react to.
    func set(_ state: String, _ content: String = "") throws { try Data(content.utf8).write(to: root.appending(path: "state/\(state)")) }
    func unset(_ state: String) throws { try FileManager.default.removeItem(at: root.appending(path: "state/\(state)")) }
    func state(_ name: String) -> String? { text("../state/\(name)") }

    func text(_ path: String) -> String? { try? String(contentsOf: root.appending(path: "home/\(path)"), encoding: .utf8) }
    func permissions(_ path: String) -> Int? { (try? FileManager.default.attributesOfItem(atPath: homePath + "/" + path)[.posixPermissions]) as? Int }
    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: homePath + "/" + path) }

    /// Puts a file into the home folder that's there before the setup.
    func add(_ path: String, _ content: String, executable: Bool = false) throws {
        let file = root.appending(path: "home/\(path)")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: file)
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path(percentEncoded: false)) }
    }

    /// Everything in the home folder, for before-and-after comparisons. Files come with a checksum.
    func inventory() throws -> [String] {
        try Self.run("cd '\(homePath)' && find . -mindepth 1 -type d | sort && find . ! -type d ! -name running -exec /usr/bin/shasum {} + | sort -k 2")
            .split(separator: "\n").map(String.init)
    }

    /// A Syncthing its owner set up without us, already running.
    func installOwnSyncthing(config: String = ".config/syncthing") throws {
        try Self.run("""
            cd '\(homePath)' && mkdir -p bin '\(config)' && ln -s '\(tools.syncthing)' bin/syncthing
            bin/syncthing generate '--home=\(homePath)/\(config)'
            """)
        try startOwnSyncthing(config: config)
    }

    func startOwnSyncthing(config: String = ".config/syncthing") throws {
        try Self.run("""
            cd '\(homePath)' && bin/syncthing serve '--home=\(homePath)/\(config)' </dev/null >/dev/null 2>&1 &
            until [ -f '\(homePath)/\(config)/index-v2/running' ]; do sleep 0.05; done
            """)
    }

    /// Ends every Syncthing on the server.
    func stopSyncthing() throws { try Self.run("find '\(homePath)' -name running -exec rm {} +") }

    /// Asks the stand-in for Syncthing.
    func settings(_ command: String, config: String = ".local/state/syncthing") throws -> String {
        try Self.run("'\(tools.syncthing)' cli '--home=\(homePath)/\(config)' \(command)").trimmingCharacters(in: .newlines)
    }

    /// Whether something becomes true within a few seconds.
    func eventually(_ condition: () throws -> Bool) async throws -> Bool {
        for _ in 0..<300 {
            if try condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    struct TookTooLong: Error { var command: String }

    @discardableResult static func run(_ command: String) throws -> String {
        // A file is complete once the command has ended. A pipe would stay open for as long as anything the
        // command left running in the background holds on to it.
        let output = FileManager.default.temporaryDirectory.appending(path: "FakeServer-\(UUID().uuidString)")
        try Data().write(to: output)
        defer { try? FileManager.default.removeItem(at: output) }
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", command]
        process.standardOutput = try FileHandle(forWritingTo: output)
        try process.run()
        let deadline = Date.now + 60
        while process.isRunning {
            guard Date.now < deadline else {
                process.terminate()
                throw TookTooLong(command: command)
            }
            usleep(5_000)
        }
        return String(decoding: try Data(contentsOf: output), as: UTF8.self)
    }
}

/// The programs `FakeServer` consists of.
///
/// macOS examines every new executable before it runs for the first time, which slows down the whole Mac
/// if there are hundreds. So there's only one set of these. It's shared by all tests, and stays in the
/// temporary folder for the next run as long as nothing in it changes.
struct FakeTools: Sendable {
    static let shared = Result { try FakeTools() }

    let folder: URL
    let linuxRelease: LinuxRelease
    let macRelease: LinuxRelease
    var ssh: URL { folder.appending(path: "ssh") }
    var syncthing: String { folder.appending(path: "syncthing").path(percentEncoded: false) }

    private init() throws {
        let content = Self.programs.sorted { $0.key < $1.key }.map { "\($0.key)\n\($0.value)" }.joined(separator: "\n")
        let hash = SHA256.hash(data: Data(content.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let parent = FileManager.default.temporaryDirectory.appending(path: "ServerSetupTests")
        let folder = parent.appending(path: "tools-\(hash)")
        self.folder = folder

        if !FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) {
            // Put together in another place, in case somebody else is running the tests as well.
            let draft = parent.appending(path: "draft-\(UUID().uuidString)")
            for (name, script) in Self.programs {
                let file = draft.appending(path: name)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("#!/bin/sh\n\(script)\n".utf8).write(to: file)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path(percentEncoded: false))
            }
            // The Linux download contains a link, so that installing it doesn't create a new executable either.
            let program = folder.appending(path: "syncthing").path(percentEncoded: false)
            try FakeServer.run("""
                cd '\(draft.path(percentEncoded: false))' && mkdir syncthing-linux-amd64-v9.1.0 syncthing-macos-universal-v9.1.0
                ln -s '\(program)' syncthing-linux-amd64-v9.1.0/syncthing && cp syncthing syncthing-macos-universal-v9.1.0/
                COPYFILE_DISABLE=1 /usr/bin/tar -czf linux-amd64 syncthing-linux-amd64-v9.1.0
                /usr/bin/zip -qry macos-universal.zip syncthing-macos-universal-v9.1.0 && mv macos-universal.zip macos-universal
                """)
            do { try FileManager.default.moveItem(at: draft, to: folder) } catch { try? FileManager.default.removeItem(at: draft) }
        }

        func release(_ platform: String) throws -> LinuxRelease {
            let archive = folder.appending(path: platform)
            let data = try Data(contentsOf: archive)
            let checksum = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return LinuxRelease(version: "v9.1.0", assets: [platform: .init(url: archive, sha256: checksum, size: Int64(data.count))])
        }
        linuxRelease = try release("linux-amd64")
        macRelease = try release("macos-universal")
    }

    /// `FAKE` is the folder of the server they run on. The script also looks in folders outside of it, and must not
    /// find a Syncthing that's installed on this Mac for real.
    private static let programs = [
        // The name of the server comes last, or before the command if there is one. For `RemoteDaemon`, a
        // file takes the place of the control socket.
        "ssh": #"""
            before='' last='' socket='' forward=''
            for argument; do
              case $last in -S) socket=$argument ;; -L) forward=$argument ;; esac
              before=$last last=$argument
            done
            case " $* " in
              *' -O forward '*)
                FAKE=$(cat "$socket")
                echo "$forward" >"$FAKE/state/forward"
                [ ! -f "$FAKE/state/no-forward" ] || exit 255
                tries=0
                until [ -f "$FAKE/state/forwarded" ] || [ "$tries" -gt 200 ]; do sleep 0.05; tries=$((tries + 1)); done
                exit ;;
              *' -G '*) cat "$(dirname "$0")/../${last#*@}/state/route" 2>/dev/null; exit ;;
            esac
            FAKE=$(cd "$(dirname "$0")/../${before#*@}" && pwd)
            for argument; do printf '%s\n' "$argument"; done >"$FAKE/state/arguments"
            env >"$FAKE/state/environment"
            [ -z "$socket" ] || echo "$FAKE" >"$socket"
            echo $$ >"$FAKE/state/pid"
            [ ! -f "$FAKE/state/turned-down" ] || kill -TERM $$
            if [ -f "$FAKE/state/refuse" ]; then cat "$FAKE/state/refuse" >&2; exit 255; fi
            cat "$FAKE/state/greeting" 2>/dev/null
            # What the real one says when the tunnel is used, right before it closes the connection.
            [ ! -f "$FAKE/state/no-tunnels" ] || {
              until [ -f "$FAKE/state/forward" ] || [ ! -f "$socket" ]; do sleep 0.02; done
              sleep 0.1
              echo 'channel 2: open failed: administratively prohibited: open failed' >&2
            } &
            log_in() {
              exec env -i HOME="$FAKE/home" FAKE="$FAKE" PATH="$(cd "$(dirname "$0")" && pwd)/bin:/usr/bin:/bin" \
                sandbox-exec -p '(version 1) (allow default) (deny file-read* process-exec* (regex #"^/(usr|usr/local|opt/homebrew)/(bin|opt|Cellar)/syncthing"))' $(cat "$FAKE/state/shell") -s
            }
            if [ -f "$FAKE/state/hang-up-after" ]; then
              (log_in) | head -n "$(cat "$FAKE/state/hang-up-after")"
              exit 255
            fi
            log_in
            """#,

        // MARK: The system

        "bin/uname": #"""
            case ${1:--s} in -s) cat "$FAKE/state/system" ;; -m) cat "$FAKE/state/machine" ;; -n) echo testbox.local ;; esac
            """#,
        "bin/id": #"""
            case $1 in -u) echo 1000 ;; -un) echo tester ;; esac
            """#,
        "bin/pgrep": "exit 1",
        // Where the script waits for a second, this is enough here.
        "bin/sleep": "exec /bin/sleep 0.05",
        "bin/curl": #"""
            [ ! -f "$FAKE/state/offline" ] || { echo 'curl: (6) Could not resolve host: github.com' >&2; exit 6; }
            [ ! -f "$FAKE/state/slow" ] || exec /bin/sleep 60
            while [ "$1" != -o ]; do shift; done
            cp "${3#file://}" "$2"
            """#,
        "bin/systemctl": #"""
            cd "$FAKE/state" || exit
            echo "$*" >>systemctl.log
            scope=system
            if [ "$1" = --user ]; then scope=user; shift; fi
            unit=$FAKE/home/.config/systemd/user/syncthing.service
            case $scope-$1 in
              system-is-system-running) if [ -f no-systemd ]; then echo offline; exit 1; else echo running; fi ;;
              system-is-active) echo inactive; exit 3 ;;
              system-*) exit 1 ;;
              user-enable) touch enabled ;;
              user-disable) rm -f enabled ;;
              user-is-enabled) [ -f enabled ] ;;
              user-is-failed) [ -f broken ] ;;
              # With `exec`, so that no shell stays behind that still holds on to the original output.
              user-start) (eval "exec $([ -f broken ] || sed -n 's/^ExecStart=//p' "$unit")") </dev/null >/dev/null 2>&1 3<&- & ;;
              user-stop) find "$FAKE/home" -name running -exec rm {} + ;;
            esac
            """#,
        "bin/loginctl": #"""
            cd "$FAKE/state" || exit
            case "$*" in
              show-user*) if [ -f linger ]; then echo Linger=yes; else echo Linger=no; fi ;;
              *enable-linger) [ ! -f no-linger ] || { echo 'Could not enable linger: Access denied' >&2; exit 1; }; touch linger ;;
              *disable-linger) rm linger ;;
            esac
            """#,
        // What a real one shows for a service that fails.
        "bin/journalctl": #"""
            cat "$FAKE/state/log" 2>/dev/null || cat <<'LOG'
            Started syncthing.service - Syncthing, set up by SyncBar.
            ERR Failed to start API (error="listen tcp 127.0.0.1:8384: bind: address already in use" log.pkg=api)
            syncthing.service: Main process exited, code=exited, status=1/FAILURE
            syncthing.service: Failed with result 'exit-code'.
            syncthing.service: Start request repeated too quickly.
            Failed to start syncthing.service - Syncthing, set up by SyncBar.
            LOG
            """#,
        "bin/crontab": #"""
            cd "$FAKE/state" || exit
            case $1 in
              -l) [ ! -e unreadable-crontab ] || { echo 'crontab: spool: Input/output error' >&2; exit 1; }
                cat crontab 2>/dev/null || { echo 'no crontab for tester' >&2; exit 1; } ;;
              -r) rm crontab ;;
              -) cat >crontab ;;
            esac
            """#,
        "bin/codesign": #"""
            [ ! -f "$FAKE/state/unsigned" ] || { echo 'test-requirement: code failed to satisfy specified code requirement(s)' >&2; exit 3; }
            """#,
        "bin/launchctl": #"""
            case $1 in
              bootstrap) "$HOME/.local/bin/syncthing" serve "--home=$HOME/Library/Application Support/Syncthing" </dev/null >/dev/null 2>&1 3<&- & ;;
              bootout) find "$HOME" -name running -exec rm {} + ;;
            esac
            """#,

        // MARK: Syncthing

        // Keeps its settings in files inside `index-v2`. The real one doesn't create that before it's started, either.
        "syncthing": #"""
            command=$1
            [ $# -eq 0 ] || shift
            case $command in --version) echo 'syncthing v9.1.0 "Test" (go1.27 linux-amd64) test@test'; exit ;; esac
            for argument; do case $argument in --home=*) home=${argument#--home=} ;; esac; done
            data=$home/index-v2
            case $command in
              generate)
                [ ! -f "${FAKE:-}/state/no-generate" ] || { echo 'no space left on device' >&2; exit 1; }
                case "$*" in *--gui-password=-*) read -r password; [ ${#password} -ge 32 ] || { echo 'weak password' >&2; exit 1; } ;; esac
                mkdir -p "$home"
                touch "$home/cert.pem" "$home/key.pem"
                printf '<configuration>\n  <gui enabled="true" tls="false">\n    <address>127.0.0.1:8384</address>\n    <apikey>secret-key</apikey>\n  </gui>\n  <options>\n    <listenAddress>tcp://0.0.0.0:22001</listenAddress>\n    <listenAddress>quic://0.0.0.0:22002</listenAddress>\n  </options>\n</configuration>\n' >"$home/config.xml"
                exit ;;
              serve)
                [ ! -f "${FAKE:-}/state/broken" ] || exit 1
                if [ ! -d "$data" ]; then
                  mkdir -p "$data/devices/N25L3X7-TTOZDR4-3FJ3XD6-EY4HAD5-ESM5ZRE-H6ISC3D-WISSYF5-OPLTEQY"
                  echo >"$data/path"
                fi
                touch "$data/running"
                # Not for ever, in case the tests are interrupted and nobody stops it.
                tenths=0
                while [ -f "$data/running" ] && [ "$tenths" -lt 600 ]; do /bin/sleep 0.1; tenths=$((tenths + 1)); done
                exit ;;
            esac
            [ -f "$data/running" ] || { echo 'connection refused' >&2; exit 1; }
            shift
            device=$data/devices/${3:-none}
            case "$*" in
              'show system') printf '{\n  "myID": "N25L3X7-TTOZDR4-3FJ3XD6-EY4HAD5-ESM5ZRE-H6ISC3D-WISSYF5-OPLTEQY",\n}\n' ;;
              'show version') printf '{\n  "version": "v9.1.0"\n}\n' ;;
              'operations shutdown') rm "$data/running" ;;
              'config devices list') ls "$data/devices" ;;
              'config devices add '*)
                for argument; do
                  case $argument in
                    --device-id=*) device=$data/devices/${argument#*=}; mkdir "$device" ;;
                    --name=*) printf '%s\n' "${argument#*=}" >"$device/name" ;;
                  esac
                done ;;
              'config folders list') ls "$data/folders" 2>/dev/null ;;
              'config folders add '*)
                for argument; do
                  case $argument in
                    --id=*) folder=$data/folders/${argument#*=}; mkdir -p "$folder" ;;
                    --label=* | --path=*) argument=${argument#--}; printf '%s\n' "${argument#*=}" >"$folder/${argument%%=*}" ;;
                  esac
                done ;;
              'config folders '*' get') cat "$data/folders/$3/$4" ;;
              'config folders '*' min-disk-free '*' set '*) printf '%s\n' "$7" >"$data/folders/$3/$5" ;;
              'config defaults folder path get') cat "$data/path" ;;
              'config defaults folder path set'*) printf '%s\n' "$6" >"$data/path" ;;
              'config devices '*' delete') rm -r "$device" ;;
              'config devices '*' get') cat "$device/$4" 2>/dev/null || echo false ;;
              'config devices '*' set '*) printf '%s\n' "$6" >"$device/$4" ;;
              *) echo "unexpected: $*" >&2; exit 1 ;;
            esac
            """#,
    ]
}
