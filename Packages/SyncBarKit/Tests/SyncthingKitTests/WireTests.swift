import Foundation
import Testing
@testable import SyncthingKit

/// Responses recorded from two real Syncthing v2.2.0 nodes (paths, names and keys replaced).
enum Fixture {
    static let directory = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Fixtures")
    static func data(_ name: String) throws -> Data { try Data(contentsOf: directory.appending(path: name)) }
    static func decode<T: Decodable>(_ name: String) throws -> T { try JSONDecoder().decode(T.self, from: data(name)) }
    static func events(_ name: String) throws -> [SyncthingEvent] {
        try data(name).split(separator: UInt8(ascii: "\n")).map { try JSONDecoder().decode(SyncthingEvent.self, from: Data($0)) }
    }
}

@Suite struct WireDateTests {
    @Test func parsesEveryShapeGoProduces() throws {
        let expected = 1_798_182_156.0 // 2026-12-25T07:02:36Z
        #expect(WireDate.parse("2026-12-25T07:02:36Z")?.timeIntervalSince1970 == expected)
        #expect(WireDate.parse("2026-12-25T09:02:36+02:00")?.timeIntervalSince1970 == expected)
        #expect(WireDate.parse("2026-12-25T03:32:36-03:30")?.timeIntervalSince1970 == expected)
        let precise = try #require(WireDate.parse("2026-12-25T09:02:36.683578123+02:00"))
        #expect(abs(precise.timeIntervalSince1970 - expected - 0.683578123) < 1e-6)
    }
    @Test(arguments: ["0001-01-01T00:00:00Z", "1970-01-01T12:00:00+12:00", "1970-01-01T00:00:00Z", "", "yesterday", "2026-12-25", "2026-12-25T20:02:36"])
    func treatsZeroTimesAndGarbageAsNever(_ text: String) { #expect(WireDate.parse(text) == nil) }
}

@Suite struct FixtureDecodingTests {
    @Test func systemStatus() throws {
        let status: SystemStatus = try Fixture.decode("system-status-peer-refused.json")
        #expect(status.startTime != nil)
        #expect(status.lastDialStatus["tcp://127.0.0.1:28001"]?.error == "dial tcp 127.0.0.1:28001: connect: connection refused")
    }
    @Test func connections() throws {
        let up = try #require((try Fixture.decode("connections-connected.json") as Connections).connections.values.first)
        #expect(up.connected && up.isLocal && up.startedAt != nil && up.outBytesTotal > 0)
        let down = try #require((try Fixture.decode("connections-disconnected.json") as Connections).connections.values.first)
        #expect(!down.connected && down.startedAt == nil && down.address.isEmpty)
    }
    @Test func configuration() throws {
        let configuration: Configuration = try Fixture.decode("config.json")
        #expect(configuration.folders.first?.label == "Docs")
        #expect(configuration.devices.count == 2)
        #expect(configuration.options.maxSendKbps == 2048 && configuration.options.limitBandwidthInLan)
    }
    @Test func folderStatusVariants() throws {
        let idle: FolderStatus = try Fixture.decode("db-status-idle.json")
        #expect(idle.state == "idle" && idle.globalBytes > 0 && idle.needItems == 0)
        let paused: FolderStatus = try Fixture.decode("db-status-paused.json")
        #expect(paused.state.isEmpty && paused.globalBytes == 0)
        #expect((try Fixture.decode("db-status-marker-missing.json") as FolderStatus).error.hasPrefix("folder marker missing"))
        #expect((try Fixture.decode("folder-errors.json") as FolderErrors).errors.first?.path == "secret")
    }
    @Test func pendingAndStatistics() throws {
        #expect((try Fixture.decode("pending-devices.json") as [String: PendingDevice]).values.first?.name == "mac-node")
        #expect((try Fixture.decode("pending-folders.json") as [String: PendingFolder])["docs"]?.offeredBy.values.first?.label == "Docs")
        let seen = (try Fixture.decode("stats-device.json") as [String: DeviceStatistics]).values.map(\.lastSeen)
        #expect(seen.contains(nil) && seen.contains { $0 != nil }, "own device has never been 'seen'; the peer has")
        #expect((try Fixture.decode("stats-folder.json") as [String: FolderStatistics])["docs"]?.lastScan != nil)
    }
    @Test func emptyObjectsDecodeToDefaults() throws {
        _ = try JSONDecoder().decode(FolderStatus.self, from: Data("{}".utf8))
        _ = try JSONDecoder().decode(Completion.self, from: Data("{}".utf8))
        _ = try JSONDecoder().decode(ConnectionInfo.self, from: Data("{}".utf8))
        #expect(try JSONDecoder().decode(FolderErrors.self, from: Data(#"{"errors":null}"#.utf8)).errors.isEmpty)
    }
}

@Suite struct EventDecodingTests {
    @Test(arguments: ["events-sender.jsonl", "events-receiver.jsonl"])
    func everyRecordedEventDecodesWithConsecutiveIDs(_ file: String) throws {
        let events = try Fixture.events(file)
        #expect(events.count > 20)
        #expect(zip(events, events.dropFirst()).allSatisfy { $1.id == $0.id + 1 })
        let unknown = Set(events.compactMap { if case .other(let type) = $0.payload { type } else { nil } })
        #expect(unknown.isSubset(of: ["LocalIndexUpdated", "RemoteIndexUpdated", "FolderRejected"]), "\(unknown)")
    }
    @Test func downloadProgressCarriesBytes() throws {
        let progress = try Fixture.events("events-receiver.jsonl").compactMap { event -> SyncthingEvent.FileProgress? in
            if case .downloadProgress(let folders) = event.payload { folders["docs"]?["big.bin"] } else { nil }
        }
        #expect(progress.count > 5)
        #expect(zip(progress, progress.dropFirst()).allSatisfy { $1.bytesDone >= $0.bytesDone && $1.bytesDone <= $1.bytesTotal })
    }
    @Test func malformedPayloadKeepsTheEventID() throws {
        let event = try JSONDecoder().decode(SyncthingEvent.self, from: Data(#"{"id":7,"time":"2026-12-25T07:02:36Z","type":"FolderSummary","data":[1]}"#.utf8))
        #expect(event.id == 7 && event.payload == .other("FolderSummary"))
    }
}

@Suite struct ConfigFileTests {
    private func file(address: String, attributes: String = #"enabled="true" tls="false""#) throws -> SyncthingConfigFile {
        try SyncthingConfigFile(xml: Data("<configuration><gui \(attributes)><address>\(address)</address><apikey>k</apikey></gui></configuration>".utf8))
    }
    @Test func readsAGeneratedFile() throws {
        let file = try SyncthingConfigFile(xml: Fixture.data("config.xml"))
        #expect(file.endpoint == SyncthingEndpoint(url: try #require(URL(string: "http://127.0.0.1:8384")), apiKey: "abc123"))
    }
    @Test(arguments: [("0.0.0.0:8384", "http://127.0.0.1:8384"), (":9000", "http://127.0.0.1:9000"), ("[::]:8384", "http://[::1]:8384"),
                      ("[::1]:8384", "http://[::1]:8384"), ("localhost:8384", "http://localhost:8384"), ("192.168.1.4:8384", "http://192.168.1.4:8384")])
    func turnsListenAddressesIntoReachableOnes(_ address: String, _ url: String) throws {
        #expect(try file(address: address).endpoint?.url.absoluteString == url)
    }
    @Test func honoursTLSAndUnusableSetups() throws {
        #expect(try file(address: "127.0.0.1:8384", attributes: #"enabled="true" tls="true""#).endpoint?.url.scheme == "https")
        #expect(try file(address: "127.0.0.1:8384", attributes: #"enabled="false""#).endpoint == nil)
        #expect(try file(address: "/var/run/syncthing.sock").endpoint == nil)
        #expect(try file(address: "127.0.0.1:99999").endpoint == nil)
        #expect(throws: SyncthingConfigFile.ReadError.self) { try SyncthingConfigFile(xml: Data("<configuration><broken".utf8)) }
        #expect(throws: SyncthingConfigFile.ReadError.missing) { try SyncthingConfigFile(home: URL(filePath: "/nonexistent")) }
    }
    /// The file of a server is none of its business.
    @Test func doesNotFollowReferencesToOtherFiles() throws {
        let secret = FileManager.default.temporaryDirectory.appending(path: "secret-\(UUID().uuidString)")
        try Data("very private".utf8).write(to: secret)
        defer { try? FileManager.default.removeItem(at: secret) }
        for address in [secret.absoluteString, secret.path(percentEncoded: false)] {
            for doctype in ["<!DOCTYPE c [<!ENTITY x SYSTEM \"\(address)\">]>", "<!DOCTYPE c [<!ENTITY % y SYSTEM \"\(address)\"> %y; <!ENTITY x \"-\">]>"] {
                let file = try? SyncthingConfigFile(xml: Data("\(doctype)<configuration><gui><address>127.0.0.1:8384</address><apikey>&x;</apikey></gui></configuration>".utf8))
                #expect(file?.apiKey.contains("private") != true)
            }
        }
    }
    @Test func changesOnlyTheAddress() throws {
        let original = try Fixture.data("config.xml")
        let edited = try SyncthingConfigFile.replacingGUIAddress(in: original, with: "127.0.0.1:18384")
        #expect(try SyncthingConfigFile(xml: edited).endpoint?.port == 18384)
        #expect(String(decoding: edited, as: UTF8.self).replacing("127.0.0.1:18384", with: "127.0.0.1:8384") == String(decoding: original, as: UTF8.self))
    }
}

@Suite struct ClientTests {
    /// Any certificate will do there, so it must not be taken for granted that an address is on this Mac.
    @Test(arguments: [("127.0.0.1", true), ("127.8.8.8", true), ("[::1]", true), ("localhost", true), ("LocalHost", true),
                      ("127.example.com", false), ("127.0.0.1.example.com", false), ("localhost.example.com", false), ("128.0.0.1", false), ("[::2]", false)])
    func knowsThisMac(_ host: String, _ isThisMac: Bool) throws {
        #expect(SyncthingEndpoint(url: try #require(URL(string: "https://\(host):8384")), apiKey: "").isLoopback == isThisMac)
    }
    /// Folder IDs come from other devices, and "x/../.." leads to the whole configuration.
    @Test(arguments: ["x/../..", "..", ".", "", "a/b", "a\\b"])
    func refusesFolderIDsThatLeadSomewhereElse(_ id: String) async throws {
        let client = SyncthingClient(endpoint: SyncthingEndpoint(url: try #require(URL(string: "http://127.0.0.1:1")), apiKey: ""))
        let refusal = SyncthingError.rejected(status: 400, message: "“\(id)” isn’t a valid folder ID.")
        await #expect(throws: refusal) { try await client.putFolder(id, [:]) }
        await #expect(throws: refusal) { try await client.patchFolder(id, [:]) }
        await #expect(throws: refusal) { try await client.deleteFolder(id) }
        // Anything else is just a name.
        for id in ["abcde-12345", "Fotos & Vidéos?#%2F", "...", "日本"] { await #expect(throws: SyncthingError.notRunning) { try await client.deleteFolder(id) } }
    }
    @Test func recognisesTheDatabaseMigrationNotice() {
        #expect(SyncthingClient.isMigrationNotice(Data("*** Database migration in progress ***\n".utf8)))
        #expect(!SyncthingClient.isMigrationNotice(Data(#"{"ping":"pong"}"#.utf8)))
    }
    @Test func reportsWhenNothingIsListening() async throws {
        let endpoint = SyncthingEndpoint(url: try #require(URL(string: "http://127.0.0.1:9")), apiKey: "x")
        await #expect(throws: SyncthingError.notRunning) { try await SyncthingClient(endpoint: endpoint).status() }
    }
}
