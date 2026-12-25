import Foundation
import SyncthingKit
import Testing
@testable import EngineKit

/// A Syncthing started by hand rather than by launchd. Talks to nobody.
final class PlainNode: Sendable {
    let home: URL
    private let pid: pid_t
    private let log: EngineLog

    /// - Parameter hasPassword: whether the web interface asks for one, as on every server that SyncBar sets up.
    init(home: URL, hasPassword: Bool = false) throws {
        self.home = home
        let binary = try #require(Official.binary)
        // Tests run side by side, and the next free port is the same for all of them until one takes it.
        let port = try #require((0..<100).lazy.map { _ in Int.random(in: 10_000..<40_000) }.first(where: FreePort.isFree))
        try Self.prepare(home, with: binary, guiPort: port)
        if hasPassword {
            let file = SyncthingConfigFile.url(inHome: home)
            let xml = try String(contentsOf: file, encoding: .utf8)
            try Data(xml.replacing("<apikey>", with: "<user>sam</user><password>secret</password><apikey>").utf8).write(to: file)
        }
        let process = Process()
        process.executableURL = binary
        process.arguments = ["serve", "--no-browser", "--home=\(home.path)"]
        process.environment = ["HOME": home.path, "STNOUPGRADE": "1", "STNORESTART": "1"]
        let output = home.appendingPathExtension("log")
        try Data().write(to: output)
        process.standardOutput = try FileHandle(forWritingTo: output)
        process.standardError = process.standardOutput
        try process.run()
        pid = process.processIdentifier
        log = EngineLog(url: output)
    }

    /// Creates a configuration that never leaves this Mac: no discovery, relays, port mapping or reports.
    static func prepare(_ home: URL, with binary: URL, guiPort: Int) throws {
        let process = Process()
        process.executableURL = binary
        process.arguments = ["generate", "--home=\(home.path)", "--no-port-probing"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        try isolate(SyncthingConfigFile.url(inHome: home), guiPort: guiPort)
    }

    static func isolate(_ configuration: URL, guiPort: Int) throws {
        let document = try XMLDocument(contentsOf: configuration)
        let root = try #require(document.rootElement())
        try #require(root.elements(forName: "gui").first?.elements(forName: "address").first).stringValue = "127.0.0.1:\(guiPort)"
        let options = try #require(root.elements(forName: "options").first)
        for (name, value) in ["listenAddress": "tcp://127.0.0.1:0", "globalAnnounceEnabled": "false", "localAnnounceEnabled": "false", "relaysEnabled": "false",
                              "natEnabled": "false", "crashReportingEnabled": "false", "startBrowser": "false", "autoUpgradeIntervalH": "0", "urAccepted": "-1", "stunServer": ""] {
            for element in options.elements(forName: name).dropFirst() { element.detach() }
            try #require(options.elements(forName: name).first).stringValue = value
        }
        try document.xmlData.write(to: configuration)
    }

    func waitUntilItAnswers() async throws {
        let endpoint = try #require(try SyncthingConfigFile(home: home).endpoint)
        for _ in 0..<200 {
            if (try? await SyncthingClient(endpoint: endpoint).status()) != nil { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Syncthing never answered. Its log ends with:\n\(log.tail(lines: 8))")
    }

    func stop() {
        kill(pid, SIGTERM)
        for _ in 0..<200 where kill(pid, 0) == 0 { usleep(50_000) }
    }
}
