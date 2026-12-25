import Foundation
import Testing
@testable import EngineKit

@Suite struct LogDiagnosisTests {
    // Lines of a real Syncthing v2.2.0, shortened where nothing depends on it.
    private static let version = #"2026-12-25 20:03:35 INF syncthing v2.2.0 "Hafnium Hornet" (go1.27.4 darwin-arm64) builder@github.syncthing.net 2026-12-08 09:51:34 UTC (log.pkg=main)"#
    private static let goodStart = version + """

    2026-12-25 20:03:35 INF Calculated our device ID (device=EDMHPKI-6UJG63Q-5XBKMSV-ZO75C7Z-YFTBL3R-SVXBGXJ-UHQ7GG5-BYLPLQ3 log.pkg=syncthing)
    2026-12-25 20:03:35 INF TCP listener starting (address=127.0.0.1:28002 log.pkg=connections)
    2026-12-25 20:03:35 INF GUI and API listening (address=127.0.0.1:28386 log.pkg=api)
    2026-12-25 20:03:35 INF Loaded configuration (name=c log.pkg=syncthing)

    """
    private static let ending = """
    2026-12-25 20:03:36 INF TCP listener shutting down (address=127.0.0.1:28002 log.pkg=connections)
    2026-12-25 20:03:36 INF Exiting (log.pkg=syncthing)

    """
    private static let locked = "2026-12-25 20:03:35 ERR Failed to acquire lock: is another Syncthing instance already running? (log.pkg=main)\n"
    private static let portTaken = version + """

    2026-12-25 20:03:35 INF TCP listener starting (address=127.0.0.1:28004 log.pkg=connections)
    2026-12-25 20:03:35 ERR Failed to start API (error="listen tcp 127.0.0.1:28384: bind: address already in use" log.pkg=syncthing)
    2026-12-25 20:03:35 ERR Failed to start API/GUI (error="listen tcp 127.0.0.1:28384: bind: address already in use" log.pkg=api)
    2026-12-25 20:03:36 INF Measured hashing performance (perf="2966.34 MB/s" log.pkg=syncthing)

    """ + ending
    private static func badConfiguration(_ error: String) -> String { version + "\n2026-12-25 20:03:35 ERR Failed to initialize config (error=\"\(error)\" log.pkg=main)\n" }

    @Test(arguments: [
        (locked, .lockedByAnotherInstance),
        (portTaken, .portInUse(28384)),
        (badConfiguration("failed to load config: XML syntax error on line 2: unexpected EOF"), .configurationInvalid("XML syntax error on line 2: unexpected EOF")),
        (badConfiguration("config file version (99) is newer than supported version (52); if this is expected, use --allow-newer-config to override"), .configurationTooNew),
        (badConfiguration("failed to load config: open /Users/sam/a \\\"b\\\"/config.xml: permission denied"), .configurationInvalid(#"open /Users/sam/a "b"/config.xml: permission denied"#)),
        (badConfiguration("failed to save default config: no space left on device"), .other("Failed to initialize config: failed to save default config: no space left on device")),
        (version + "\n2026-12-25 20:03:35 ERR Error opening database (error=EOF log.pkg=main)\n", .other("Error opening database: EOF")),
        (version + "\n2026-12-25 20:03:35 WRN Failed to list folders (error=\"disk I/O error\" log.pkg=syncthing)\n" + ending, .other("Failed to list folders: disk I/O error")),
        ("syncthing: error: unknown flag --no-such-flag\n", .other("syncthing: error: unknown flag --no-such-flag")),
        (goodStart + "panic: runtime error: index out of range [3] with length 3\n\ngoroutine 1 [running]:\nmain.main()\n", .other("panic: runtime error: index out of range [3] with length 3")),
        (goodStart + ending + "2026-12-25 20:09:12 ERR Syncthing stopped with error (error=\"database disk image is malformed\" log.pkg=main)\n", .other("Syncthing stopped with error: database disk image is malformed")),
        (version + "\n2026-12-25 20:03:35 ERR A complaint nobody has seen before (log.pkg=main)\n", .other("A complaint nobody has seen before")),
    ] as [(String, EngineLogDiagnosis)])
    func findsTheReason(_ log: String, _ expected: EngineLogDiagnosis) {
        #expect(EngineLogDiagnosis(log: log) == expected)
        #expect(EngineLogDiagnosis(log: Self.goodStart + Self.ending + log) == expected, "after a run that went well")
        #expect(EngineLogDiagnosis(log: Self.goodStart + log) == expected, "after a run that was killed")
        #expect(EngineLogDiagnosis(log: log + log) == expected, "and again ten seconds later")
        #expect(EngineLogDiagnosis(log: log + Self.goodStart) == nil, "an old failure followed by a good start")
        #expect(EngineLogDiagnosis(log: log + Self.version) == nil, "the next attempt is under way")
    }

    @Test func theLatestFailureCounts() {
        #expect(EngineLogDiagnosis(log: Self.locked + Self.portTaken) == .portInUse(28384))
        #expect(EngineLogDiagnosis(log: Self.portTaken + Self.locked) == .lockedByAnotherInstance)
    }

    @Test func everydayTroubleIsNoFailedStart() {
        let trouble = """
        2026-12-25 20:05:58 ERR Failed to create folder root directory (folder.id=nope folder.type=sendreceive error="mkdir /Volumes/NoSuchDisk: permission denied" log.pkg=model)
        2026-12-25 20:05:58 WRN Failed to listen (TCP) (error="listen tcp 0.0.0.0:22000: bind: address already in use" log.pkg=connections)

        """
        #expect(EngineLogDiagnosis(log: Self.goodStart + trouble) == nil)
        #expect(EngineLogDiagnosis(log: Self.goodStart + trouble + Self.ending) == nil)
        // A folder can complain before the actual reason comes up.
        #expect(EngineLogDiagnosis(log: Self.version + "\n" + trouble + Self.portTaken.split(separator: "\n").dropFirst().joined(separator: "\n")) == .portInUse(28384))
        #expect(EngineLogDiagnosis(log: "") == nil)
    }

    @Test func aLogThatBeginsInTheMiddleIsFromARunThatWentWell() throws {
        let sandbox = try Sandbox()
        let manager = EngineManager(paths: sandbox.paths, launchd: FakeLaunchd().launchd)
        let trouble = "2026-12-25 20:05:58 ERR Failed initial scan (error=\"folder path missing\" folder.id=nope log.pkg=model)\n"
        let long = Self.goodStart + String(repeating: trouble, count: 3000)
        try sandbox.write(long, to: "Logs/syncthing.log")
        #expect(manager.diagnosis() == nil)
        try sandbox.write(long + Self.portTaken, to: "Logs/syncthing.log")
        #expect(manager.diagnosis() == .portInUse(28384))
    }

    @Test func splitsALine() {
        let entry = LogEntry(#"2026-12-25 20:05:57 ERR Failed initial scan (once more) (error="say \"hi\" (now)" folder.id=nope log.pkg=model)"#)
        #expect(entry.level == "ERR" && entry.message == "Failed initial scan (once more)" && entry.error == #"say "hi" (now)"#)
        #expect(LogEntry("goroutine 1 [running]:").level == nil)
        #expect(LogEntry("2026-12-25 20:05:57 INF Exiting").message == "Exiting")
    }
}

@Suite struct LogFileTests {
    private let sandbox: Sandbox
    private let log: EngineLog

    init() throws {
        sandbox = try Sandbox()
        log = EngineLog(url: sandbox("Logs/syncthing.log"))
    }

    @Test func returnsTheLastLines() throws {
        #expect(log.tail(lines: 10).isEmpty, "no file yet")
        try sandbox.write("one\ntwo\n\nthree\n", to: "Logs/syncthing.log")
        #expect(log.tail(lines: 2) == "two\nthree")
        #expect(log.tail(lines: 99) == "one\ntwo\nthree")
        #expect(log.tail(lines: 0).isEmpty && log.tail(lines: -1).isEmpty)
    }

    @Test func readsOnlyTheEndOfABigFile() throws {
        let line = "2026-12-25 20:05:57 INF Größe – 日本語 🎁 line "
        try sandbox.write((1...200_000).map { line + "\($0)\n" }.joined(), to: "Logs/syncthing.log")
        let tail = log.tail(lines: 500).split(separator: "\n")
        #expect(tail.count == 500 && tail.last == "\(line)200000" && tail.first == "\(line)199501")
        // Wherever the cut falls, even inside a character, the text starts with a whole line.
        for size in 1000..<1080 {
            let end = log.tail(bytes: size)
            #expect(end.hasPrefix("2026") && end.utf8.count <= size)
        }
    }

    @Test func removesOnlyItsOwnFiles() throws {
        try sandbox.write("a", to: "Logs/syncthing.log")
        try sandbox.write("b", to: "Logs/syncthing.log.1")
        try sandbox.write("c", to: "Logs/other.log")
        log.delete()
        #expect(sandbox.files(in: "Logs") == ["other.log"])
        try FileManager.default.removeItem(at: sandbox("Logs/other.log"))
        log.delete()
        #expect(sandbox.files().isEmpty)
    }
}
