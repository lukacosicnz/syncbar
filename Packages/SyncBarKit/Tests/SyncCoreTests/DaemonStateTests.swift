import Foundation
import SyncthingKit
import Testing
@testable import SyncCore

/// Builds daemon answers from JSON, the way they arrive.
enum Wire {
    static let me = "MITNKHL-BCM2FTB-WXW4FDD-NG3UM47-CD2M5BX-YA3HIZY-HQIUZOC-UG42OAS"
    static let server = "CLV65TA-PYDGGLZ-BRDZTLS-7HNV3XI-EUNPCL4-7Y22BTZ-GUBL2NC-XEQ2SAR"
    static let serverID = DeviceID(trusted: server)
    static let now = Date(timeIntervalSince1970: 1_798_200_000)

    static func decode<T: Decodable>(_ json: String) throws -> T { try JSONDecoder().decode(T.self, from: Data(json.utf8)) }
    static func stamp(_ date: Date) -> String { date.formatted(.iso8601) }

    static func configuration(folderType: String = "sendreceive", path: String = "/Users/me/Docs", paused: Bool = false, devicePaused: Bool = false,
                              addresses: String = #"["tcp://203.0.113.5:22000"]"#, shared: Bool = true) throws -> Configuration {
        try decode("""
        {"folders":[{"id":"docs","label":"Docs","path":"\(path)","type":"\(folderType)","paused":\(paused),
          "devices":[{"deviceID":"\(me)"}\(shared ? #",{"deviceID":"\#(server)"}"# : "")]}],
         "devices":[{"deviceID":"\(me)","name":"Mac"},{"deviceID":"\(server)","name":"box","addresses":\(addresses),"paused":\(devicePaused)}],
         "options":{},"gui":{}}
        """)
    }
    static func status(dials: String = "{}") throws -> SystemStatus {
        try decode(#"{"myID":"\#(me)","startTime":"2026-12-25T07:02:36Z","tilde":"/Users/me","sys":1000,"lastDialStatus":\#(dials)}"#)
    }
    static func connection(_ connected: Bool, type: String = "tcp-client", since: Date = now - 3600) throws -> ConnectionInfo {
        try decode(#"{"connected":\#(connected),"type":"\#(type)","address":"203.0.113.5:22000","startedAt":"\#(stamp(since))","clientVersion":"v2.2.0"}"#)
    }

    /// A healthy setup: one folder, one connected server, nothing to do.
    static func healthy(folder: String = #"{"state":"idle","globalBytes":1000,"globalFiles":10}"#, completion: String = #"{"completion":100,"globalBytes":1000,"remoteState":"valid"}"#,
                        configuration: Configuration? = nil, connected: Bool = true) throws -> DaemonState {
        var state = DaemonState()
        state.status = try status()
        state.configuration = try configuration ?? self.configuration()
        state.folders["docs"] = try decode(folder)
        state.completion["docs"] = [serverID: try decode(completion)]
        state.connections[server] = try connection(connected)
        return state
    }
    static func context(settled: Bool = true, now: Date = now) -> SnapshotContext {
        var engine = EngineInfo()
        engine.phase = .running
        return SnapshotContext(now: now, engine: engine, settlesAt: settled ? .distantPast : now + 10)
    }
    static func events(_ name: String) throws -> [SyncthingEvent] {
        let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Fixtures/\(name)")
        return try Data(contentsOf: url).split(separator: UInt8(ascii: "\n")).map { try JSONDecoder().decode(SyncthingEvent.self, from: Data($0)) }
    }
}

@Suite struct StatusTests {
    private func status(_ state: DaemonState, _ change: (inout SnapshotContext) -> Void = { _ in }) -> OverallStatus {
        var context = Wire.context()
        change(&context)
        return state.makeSnapshot(context).status
    }

    @Test func everythingFine() throws {
        let snapshot = try Wire.healthy().makeSnapshot(Wire.context())
        #expect(snapshot.status == .upToDate)
        #expect(snapshot.problems.isEmpty)
        #expect(snapshot.headline == "Up to date")
        #expect(snapshot.detail() == "\(Format.bytes(1000)) in 1 folder")
    }

    @Test func aSecondServerThatIsMissingIsMentioned() throws {
        var snapshot = try Wire.healthy().makeSnapshot(Wire.context())
        var other = snapshot.servers[0]
        other.id = DeviceID(trusted: Wire.me)
        other.name = "attic"
        other.link = .offline(.noResponse(port: 22000))
        other.pendingBytes = 5000
        snapshot.servers.append(other)
        #expect(snapshot.resolvedStatus() == .upToDate)
        #expect(snapshot.detail() == "attic is offline · 5 kB waiting".replacing(" ", with: "\u{A0}").replacing("\u{A0}·\u{A0}", with: " · "))
        other.link = .paused
        snapshot.servers[1] = other
        #expect(snapshot.detail() == "\(Format.bytes(1000)) in 1 folder", "on purpose")
    }

    @Test func downloadingAndUploading() throws {
        #expect(status(try Wire.healthy(folder: #"{"state":"syncing","globalBytes":1000,"needBytes":400,"needFiles":2}"#)) == .syncing)
        let uploading = try Wire.healthy(completion: #"{"completion":60,"globalBytes":1000,"needBytes":400,"needItems":2,"remoteState":"valid"}"#)
        #expect(status(uploading) == .syncing)
        #expect(uploading.workload().upload[Wire.serverID] == 400)
    }

    /// A new file on one server, which neither this Mac nor the other server has yet.
    @Test func whatEveryoneIsMissingIsNotAnUpload() throws {
        var state = try Wire.healthy(folder: #"{"state":"syncing","globalBytes":1000,"needBytes":400,"needFiles":1}"#,
                                     completion: #"{"completion":50,"globalBytes":1000,"needBytes":500,"needItems":3,"remoteState":"valid"}"#)
        #expect(state.workload().upload == [Wire.serverID: 500], "with a single server, what each is missing is with the other one")
        state.configuration?.folders[0].devices.append(FolderConfiguration.Member(deviceID: DeviceID(trusted: "P56IOI7-MZJNU2Y-IQGDREY-DM2MGTI-MGL3BXN-PQ6W5BM-TBBZ4TJ-XZWICQ2")))
        #expect(state.workload().upload == [Wire.serverID: 100])
        #expect(state.workload().download == 400)
        #expect(state.workload().items == 3)
        #expect(state.makeSnapshot(Wire.context()).folders[0].outgoingBytes == 100)

        // Unless they are different files.
        state.overlaps = [Delivery(folder: "docs", server: Wire.serverID): Amount()]
        #expect(state.workload().upload == [Wire.serverID: 500])
        #expect(state.workload().items == 4)
    }

    @Test func onlyDeletionsLeftStillCountsAsWork() throws {
        #expect(status(try Wire.healthy(folder: #"{"state":"syncing","globalBytes":1000,"needDeletes":3}"#)) == .syncing)
    }

    @Test func aFolderTheServerHasNotAcceptedIsAProblemNotATransfer() throws {
        let snapshot = try Wire.healthy(completion: #"{"completion":0,"globalBytes":1000,"needBytes":1000,"needItems":10,"remoteState":"notSharing"}"#).makeSnapshot(Wire.context())
        #expect(snapshot.transfer.uploadRemaining == 0)
        #expect(snapshot.status == .attention(count: 1))
        #expect(snapshot.problems == [.folderNotAccepted(folderID: "docs", name: "Docs", serverID: Wire.serverID, serverName: "box")])
    }

    @Test func aFolderThatStoppedIsNotATransferEither() throws {
        let snapshot = try Wire.healthy(folder: #"{"state":"error","error":"folder path missing","globalBytes":1000,"needBytes":10}"#,
                                        completion: #"{"completion":60,"globalBytes":1000,"needBytes":400,"needItems":2,"remoteState":"valid"}"#).makeSnapshot(Wire.context())
        #expect(!snapshot.transfer.isActive)
        #expect(snapshot.status == .attention(count: 1))
    }

    @Test func mismatchedEncryptionExplainsTheMissingServer() throws {
        var state = try Wire.healthy(connected: false)
        let dropped: SyncthingEvent = try Wire.decode(#"{"id":1,"time":"2026-12-25T07:02:36Z","type":"DeviceDisconnected","data":{"id":"\#(Wire.server)","error":"different encryption passwords used"}}"#)
        _ = state.apply(dropped)
        #expect(state.makeSnapshot(Wire.context()).servers[0].link == .offline(.encryptionMismatch))
        // It reconnects and is dropped again every few seconds. The reason must not flicker away.
        let connected: SyncthingEvent = try Wire.decode(#"{"id":2,"time":"2026-12-25T07:02:39Z","type":"DeviceConnected","data":{"id":"\#(Wire.server)"}}"#)
        _ = state.apply(connected)
        #expect(state.makeSnapshot(Wire.context()).servers[0].link == .offline(.encryptionMismatch))
    }

    /// Syncthing announces what it can't write, but not what it can't read.
    @Test func looksForUnreadableItemsAfterEveryScan() throws {
        var state = try Wire.healthy(folder: #"{"state":"scanning","globalBytes":1000,"globalFiles":10}"#)
        let done: SyncthingEvent = try Wire.decode(#"{"id":1,"time":"2026-12-25T07:02:36Z","type":"StateChanged","data":{"folder":"docs","from":"scanning","to":"idle"}}"#)
        #expect(state.apply(done) == [.fileErrors("docs"), .statistics])
        // After the very first one, its size is news as well.
        state = try Wire.healthy(folder: #"{"state":"scanning"}"#)
        #expect(state.apply(done) == [.folder("docs"), .statistics])
    }

    /// A server says which folders it takes part in when it connects. About one that was shared with it since then it
    /// says something as soon as it has accepted it, and nothing if that is up to its owner.
    @Test func aSilentServerIsNotUpToDate() throws {
        var state = try Wire.healthy(completion: #"{"completion":0,"globalBytes":1000,"needBytes":1000,"needItems":10,"remoteState":"unknown"}"#)
        let context = Wire.context(), later = Wire.context(now: context.now + 20)
        state.noteConnections(at: context.now)
        #expect(state.makeSnapshot(context).status == .scanning)
        #expect(state.makeSnapshot(context).detail() == "Waiting for box")
        state.noteConnections(at: later.now)
        #expect(state.makeSnapshot(later).problems == [.folderNotAccepted(folderID: "docs", name: "Docs", serverID: Wire.serverID, serverName: "box")])

        let answer: SyncthingEvent = try Wire.decode(#"{"id":1,"time":"2026-12-25T07:02:36Z","type":"ClusterConfigReceived","data":{"device":"\#(Wire.server)"}}"#)
        #expect(state.apply(answer) == [.connections, .folder("docs")])
        state.completion["docs"]?[Wire.serverID] = try Wire.decode(#"{"completion":100,"globalBytes":1000,"remoteState":"valid"}"#)
        state.noteConnections(at: later.now)
        #expect(state.makeSnapshot(later).status == .upToDate)
        // Nothing is known at all, no matter for how long.
        state.completion = [:]
        for time in [later, Wire.context(now: later.now + 600)] {
            state.noteConnections(at: time.now)
            #expect(state.makeSnapshot(time).status == .scanning && state.makeSnapshot(time).problems.isEmpty)
        }
        #expect(state.unknownFolders == ["docs"], "so it's asked for again")
        // Nobody can answer while they're away.
        state.connections = [:]
        state.noteConnections(at: later.now)
        #expect(state.unanswered.isEmpty)
    }

    /// When a folder is shared with a server that accepts it by itself, the server's answer first seems to say no.
    @Test func aServerMayTakeAMomentToAcceptAFolder() throws {
        var state = try Wire.healthy(completion: #"{"completion":0,"globalBytes":1000,"needBytes":1000,"needItems":10,"remoteState":"notSharing"}"#)
        state.noteConnections(at: Wire.now)
        #expect(state.makeSnapshot(Wire.context()).status == .scanning)
        let later = Wire.context(now: Wire.now + 20)
        state.noteConnections(at: later.now)
        #expect(state.makeSnapshot(later).status == .attention(count: 1))
    }

    @Test func aFolderThatIsPausedOnTheServerIsOnlyFineIfNothingIsMissing() throws {
        func snapshot(missing: Int) throws -> SyncSnapshot {
            try Wire.healthy(completion: #"{"completion":60,"globalBytes":1000,"needBytes":\#(missing * 100),"needItems":\#(missing),"remoteState":"paused"}"#).makeSnapshot(Wire.context())
        }
        #expect(try snapshot(missing: 0).status == .upToDate)
        #expect(try snapshot(missing: 4).status == .attention(count: 1))
        #expect(try snapshot(missing: 4).problems.first?.title == "“Docs” is paused on box")
    }

    /// Two servers: box has everything. The other one is asked about here.
    private func withAttic(paused: Bool = false, _ folder: String = #"{"state":"idle","globalBytes":1000}"#) throws -> DaemonState {
        var state = try Wire.healthy(folder: folder)
        var device = try #require(state.configuration?.devices.first { $0.deviceID == Wire.serverID })
        (device.deviceID, device.name, device.paused) = (FakeDaemon.b, "attic", paused)
        state.configuration?.devices.append(device)
        return state
    }

    @Test func nobodyMissesAServerThatWasPausedOnPurpose() throws {
        var state = try withAttic(paused: true)
        var other = try #require(state.configuration?.folders.first)
        other.id = "pics"
        other.devices[1].deviceID = FakeDaemon.b
        state.configuration?.folders.append(other)
        state.folders["pics"] = try Wire.decode(#"{"state":"idle","globalBytes":9000,"needBytes":5000,"needFiles":2}"#)
        #expect(status(state) == .upToDate)
        #expect(state.makeSnapshot(Wire.context()).folder("pics")?.state == .outOfDate)
    }

    /// It's up to the server to say that it's offline. The folder isn't being uploaded.
    @Test func aServerThatIsAwayDoesNotMakeAFolderLookBusy() throws {
        var state = try withAttic()
        state.configuration?.folders[0].devices.append(FolderConfiguration.Member(deviceID: FakeDaemon.b))
        state.completion["docs"]?[FakeDaemon.b] = try Wire.decode(#"{"completion":10,"globalBytes":1000,"needBytes":900,"needItems":9,"remoteState":"unknown"}"#)
        #expect(state.makeSnapshot(Wire.context()).folders[0].outgoingItems == 0)
        state.connections = [:]
        #expect(state.makeSnapshot(Wire.context()).folders[0].outgoingItems == 9, "nobody is there who could be busy")
    }

    @Test func blamesTheServerThatHasTheFiles() throws {
        var state = try withAttic(#"{"state":"syncing","globalBytes":9000000000,"needBytes":5000000000,"needFiles":2}"#)
        state.configuration?.folders[0].devices.append(FolderConfiguration.Member(deviceID: FakeDaemon.b))
        state.connections[FakeDaemon.b.rawValue] = try Wire.connection(true)
        state.completion["docs"] = [Wire.serverID: try Wire.decode(#"{"globalBytes":9000000000,"needBytes":5000000000,"needItems":2,"remoteState":"valid"}"#),
                                    FakeDaemon.b: try Wire.decode(#"{"completion":100,"globalBytes":9000000000,"remoteState":"valid"}"#)]
        var context = Wire.context()
        context.job.isStalled = true
        #expect(state.makeSnapshot(context).problems == [.transferStalled(serverName: "attic")], "box is waiting for them itself")
        state.completion["docs"]?[FakeDaemon.b]?.needItems = 2
        #expect(state.makeSnapshot(context).problems == [.transferStalled(serverName: nil)])
    }

    @Test(arguments: [("sh.brew.syncthing", true), ("homebrew.mxcl.syncthing", true), ("com.example.brew.syncthing", false)])
    func knowsWhoUpdatesAnotherSyncthing(_ label: String, _ isFromHomebrew: Bool) {
        var engine = EngineInfo()
        engine.management = .launchAgent(label: label)
        #expect(engine.isFromHomebrew == isFromHomebrew)
    }

    @Test func aFolderShowsUpOnceItIsSetUp() throws {
        var state = try Wire.healthy()
        state.adding = ["docs"]
        #expect(state.makeSnapshot(Wire.context()).status == .setUp(.folder))
    }

    /// Right after it was added, a folder is empty and has nothing to do, as far as Syncthing knows.
    @Test func aFolderIsNotUpToDateBeforeItsFirstScan() throws {
        var state = try Wire.healthy(folder: #"{"state":"idle","globalBytes":0}"#)
        state.folderStatistics["docs"] = try Wire.decode(#"{"lastScan":"0001-01-01T00:00:00Z"}"#)
        #expect(status(state) == .scanning)
        state.folderStatistics["docs"] = try Wire.decode(#"{"lastScan":"2026-12-25T07:02:36Z"}"#)
        #expect(status(state) == .upToDate)
        state.folders = [:]
        #expect(status(state) == .scanning, "nothing is known about it yet")
    }

    @Test func remembersWhoTookPartInTheLastConnection() throws {
        var state = try Wire.healthy()
        let connected: SyncthingEvent = try Wire.decode(#"{"id":1,"time":"2026-12-25T07:02:36Z","type":"DeviceConnected","data":{"id":"\#(Wire.server)"}}"#)
        let greeted: SyncthingEvent = try Wire.decode(#"{"id":2,"time":"2026-12-25T07:02:37Z","type":"ClusterConfigReceived","data":{"device":"\#(Wire.server)"}}"#)
        _ = state.apply(greeted, isReplay: true)
        #expect(state.welcomed == [Wire.serverID])
        _ = state.apply(connected)
        #expect(state.welcomed.isEmpty)

        // Two more connections, on which nobody says hello again. Then all of them end, which is reported once.
        for event in [greeted, connected, connected] { _ = state.apply(event) }
        #expect(state.welcomed == [Wire.serverID])
        _ = state.apply(try Wire.decode(#"{"id":3,"time":"2026-12-25T07:02:38Z","type":"DeviceDisconnected","data":{"id":"\#(Wire.server)","error":"EOF"}}"#))
        #expect(state.welcomed == [Wire.serverID])
        _ = state.apply(connected)
        #expect(state.welcomed.isEmpty)
    }

    @Test func sendOnlyFoldersDoNotWaitForDownloadsTheyWillNeverMake() throws {
        let state = try Wire.healthy(folder: #"{"state":"idle","globalBytes":1000,"needBytes":400,"needFiles":2}"#, configuration: Wire.configuration(folderType: "sendonly"))
        let snapshot = state.makeSnapshot(Wire.context())
        #expect(snapshot.transfer.downloadRemaining == 0)
        #expect(snapshot.folders[0].state == .upToDate)
        #expect(snapshot.problems == [.unexpectedServerChanges(folderID: "docs", name: "Docs", count: 2)])
    }

    @Test func receiveOnlyFoldersReportLocalChanges() throws {
        let state = try Wire.healthy(folder: #"{"state":"idle","globalBytes":1000,"receiveOnlyTotalItems":4}"#, configuration: Wire.configuration(folderType: "receiveonly"))
        #expect(state.makeSnapshot(Wire.context()).problems == [.unexpectedLocalChanges(folderID: "docs", name: "Docs", count: 4)])
    }

    @Test func offlineReasonsWinInTheRightOrder() throws {
        let offline = try Wire.healthy(connected: false)
        #expect(status(offline) == .serverOffline)
        #expect(status(offline) { $0.isMacOffline = true } == .macOffline)
        #expect(status(offline) { $0.settlesAt = Wire.now + 5 } == .connecting, "right after launch or wake it is too early to say offline")
        let paused = try Wire.healthy(configuration: Wire.configuration(devicePaused: true), connected: false)
        #expect(status(paused) { $0.pause = PauseState(reason: .battery) } == .paused(PauseState(reason: .battery)))
        #expect(status(try Wire.healthy()) { $0.pause = PauseState(reason: .battery) } == .upToDate, "somebody has resumed it")
        #expect(status(offline) { $0.engine.phase = .stopped } == .stopped, "a stopped daemon explains everything else")
        // A connection over VPN or loopback counts even if macOS thinks there is no network.
        #expect(status(try Wire.healthy()) { $0.isMacOffline = true } == .upToDate)
    }

    @Test func pausedFoldersKeepTheirLastKnownSize() throws {
        var context = Wire.context()
        context.rememberedSizes = ["docs": .init(bytes: 5000, files: 7)]
        let state = try Wire.healthy(folder: #"{"state":""}"#, configuration: Wire.configuration(paused: true))
        let snapshot = state.makeSnapshot(context)
        #expect(snapshot.folders[0].totalBytes == 5000 && snapshot.folders[0].state == .paused)
        #expect(snapshot.status == .paused(PauseState(reason: .user)))
    }

    /// Syncthing doesn't say anything about a paused folder, so the last thing it said is still there.
    @Test func whatAPausedFolderIsMissingDoesNotWaitForTheServer() throws {
        let need = #"{"completion":60,"globalBytes":1000,"needBytes":400,"needItems":2,"remoteState":"valid"}"#
        var state = try Wire.healthy(completion: need)
        #expect(state.makeSnapshot(Wire.context()).servers[0].pendingItems == 2)
        state.configuration?.folders[0].paused = true
        let server = state.makeSnapshot(Wire.context()).servers[0]
        #expect(server.pendingItems == 0 && server.pendingBytes == 0 && server.completion == 1)
    }

    @Test func setupComesBeforeStatus() throws {
        var state = try Wire.healthy()
        state.configuration = try Wire.decode(#"{"folders":[],"devices":[{"deviceID":"\#(Wire.me)"}],"options":{},"gui":{}}"#)
        #expect(status(state) == .setUp(.server))
        #expect(state.makeSnapshot(Wire.context()).servers.isEmpty, "this Mac's own entry isn't a server")
    }

    @Test(arguments: [
        ("folder path missing", "/Users/me/Docs", FolderFailure.missing(volume: nil)),
        ("folder path missing", "/Volumes/Backup/Docs", .missing(volume: "Backup")),
        ("folder marker missing (this indicates potential data loss, search docs/forum …)", "/Users/me/Docs", .markerMissing),
        ("insufficient space on disk for database (/x): current 0.50 % < required 1 %", "/Users/me/Docs", .diskFull),
        ("scan: open /Users/me/x: operation not permitted", "/Users/me/Docs", .blockedByMacOS),
        (#"loading ignores: invalid pattern "[bad" in ignore file: parse error: unexpected end of input"#, "/Users/me/Docs", .invalidIgnorePattern("“[bad” isn’t a valid pattern.")),
        ("something new", "/Users/me/Docs", .other("something new")),
    ])
    func classifiesFolderFailures(_ message: String, _ path: String, _ expected: FolderFailure) throws {
        var state = try Wire.healthy(configuration: Wire.configuration(path: path))
        state.folders["docs"] = try Wire.decode(String(decoding: JSONEncoder().encode(["state": "error", "error": message]), as: UTF8.self))
        let snapshot = state.makeSnapshot(Wire.context())
        #expect(snapshot.folders[0].state == .failed(expected))
        #expect(snapshot.status == .attention(count: 1))
        #expect(!(try #require(snapshot.problems.first)).message.isEmpty)
    }

    @Test func aWholeFolderBlockedByPrivacyGetsTheSpecificFix() throws {
        var state = try Wire.healthy(folder: #"{"state":"idle","globalBytes":1000,"errors":2}"#)
        state.fileErrors["docs"] = [FileError(path: "a", error: "scan: open a: operation not permitted"), FileError(path: "b", error: "scan: open b: operation not permitted")]
        #expect(state.makeSnapshot(Wire.context()).problems.first?.actions.first == .allowFullDiskAccess)
        state.fileErrors["docs"]?.append(FileError(path: "c", error: "permission denied"))
        #expect(state.makeSnapshot(Wire.context()).problems.first == .filesFailed(folderID: "docs", name: "Docs", count: 2, sample: nil))
    }

    @Test func relayHintWaitsUntilTheConnectionHasSettled() throws {
        var state = try Wire.healthy()
        state.connections[Wire.server] = try Wire.connection(true, type: "relay-client", since: Wire.now - 10)
        #expect(state.makeSnapshot(Wire.context()).problems.isEmpty)
        state.connections[Wire.server] = try Wire.connection(true, type: "relay-client", since: Wire.now - 120)
        #expect(state.makeSnapshot(Wire.context()).problems == [.serverUsesRelay(Wire.serverID, name: "box")])
        #expect(status(state) == .upToDate, "slow isn't broken")
    }

    @Test func expandsTheDaemonsTilde() throws {
        #expect(try Wire.healthy(configuration: Wire.configuration(path: "~/Docs")).makeSnapshot(Wire.context()).folders[0].path == "/Users/me/Docs")
    }
}

@Suite struct OfflineReasonTests {
    private func reason(_ dials: [String: String?], addresses: [String] = ["tcp://203.0.113.5:22000"], discovered: [String] = [], dialled: Date = Wire.now - 5,
                        seen: Date? = nil, lasted: Double = 0, welcomed: Bool = false, disconnect: String? = nil) throws -> OfflineReason {
        let probes = try dials.mapValues { error -> SystemStatus.Probe in
            try Wire.decode(#"{"when":"\#(Wire.stamp(dialled))","error":\#(error.map { "\"\($0)\"" } ?? "null")}"#)
        }
        let statistics: DeviceStatistics = try Wire.decode(#"{"lastSeen":"\#(seen.map(Wire.stamp) ?? "1970-01-01T12:00:00+12:00")","lastConnectionDurationS":\#(lasted)}"#)
        return OfflineReason(addresses: addresses, discovered: discovered, dials: probes, statistics: statistics, disconnect: disconnect, wasWelcomed: welcomed, isMacOffline: false, now: Wire.now)
    }

    /// Error texts as Syncthing v2.2.0 reported them.
    @Test func readsDialErrors() throws {
        let address = "tcp://203.0.113.5:22000"
        #expect(try reason([address: "dial tcp 203.0.113.5:22000: connect: connection refused"]) == .connectionRefused(port: 22000))
        #expect(try reason([address: "dial tcp 203.0.113.5:22000: i/o timeout"]) == .noResponse(port: 22000))
        #expect(try reason([address: "dial tcp 203.0.113.5:22000: connect: no route to host"]) == .noResponse(port: 22000), "a public address has nothing to do with local network privacy")
        #expect(try reason(["tcp://192.168.1.4:22000": "dial tcp 192.168.1.4:22000: connect: no route to host"], addresses: ["tcp://192.168.1.4:22000"]) == .noRoute)
        #expect(try reason(["tcp://no-such-host.invalid:22000": "dial tcp: lookup no-such-host.invalid: no such host"], addresses: ["tcp://no-such-host.invalid:22000"]) == .hostNotFound("no-such-host.invalid"))
    }
    @Test func recognisesAServerThatDoesNotKnowThisMac() throws {
        #expect(try reason(["tcp://203.0.113.5:22000": nil], seen: Wire.now - 6, lasted: 1.7) == .notAccepted)
        #expect(try reason([:], seen: Wire.now - 6, lasted: 5000) != .notAccepted, "a long connection that just dropped was accepted before")
    }
    /// A server that goes down seconds after connecting leaves nearly the same traces.
    @Test func aShortButGoodConnectionIsNotARefusal() throws {
        let address = "tcp://203.0.113.5:22000"
        #expect(try reason([address: nil], dialled: Wire.now - 9, seen: Wire.now - 6, lasted: 3, welcomed: true) == .unknown)
        #expect(try reason([address: "connect: connection refused"], dialled: Wire.now - 2, seen: Wire.now - 6, lasted: 3) == .connectionRefused(port: 22000))
    }
    @Test func recognisesAnotherDeviceAtTheAddress() throws {
        let address = "tcp://203.0.113.5:22000"
        #expect(try reason([address: "unexpected device id, expected \(Wire.server) got AAAAAAA"], seen: Wire.now - 600, lasted: 5000) == .wrongDevice, "the server was reinstalled")
        #expect(try reason([address: nil], dialled: Wire.now - 100, seen: Wire.now - 1, lasted: 99) == .unknown, "this attempt led to the connection that has just ended")
    }
    /// It's the right server, but it hangs up before saying hello.
    @Test func recognisesAServerThatTurnsThisMacAway() throws {
        let address = "tcp://203.0.113.5:22000"
        #expect(try reason([address: nil]) == .notAccepted, "paused there")
        #expect(try reason([address: nil], dialled: Wire.now - 1) == .unknown, "it may be about to say hello")
        #expect(try reason([address: nil], seen: Wire.now - 60, lasted: 5000) == .staleConnection)
        #expect(try reason([address: nil], addresses: ["dynamic"], discovered: [address], seen: Wire.now - 60, lasted: 5000) == .staleConnection)
    }
    /// What Syncthing said after this Mac had changed networks.
    @Test func recognisesAServerThatHoldsOnToADeadConnection() throws {
        let error = "handling index-update for projects: projects: folder is not running"
        #expect(try reason(["tcp://203.0.113.5:22000": nil], seen: Wire.now - 6, lasted: 1.1, disconnect: error) == .staleConnection)
        #expect(try reason([:], seen: Wire.now - 1000, lasted: 1.1, disconnect: error) == .unknown, "it's gone for another reason by now")
    }
    @Test func ignoresAddressesThatAreNoLongerConfigured() throws {
        #expect(try reason(["tcp://198.51.100.1:22000": "dial tcp: connect: connection refused"]) == .unknown)
    }
    @Test func discoveryOnly() throws {
        #expect(try reason([:], addresses: ["dynamic"]) == .notDiscovered)
        // The daemon lists attempts for all servers together. These have nothing to do with this one…
        let refused = ["tcp://192.168.1.4:22001": "connect: connection refused"]
        #expect(try reason(refused, addresses: ["dynamic"]) == .notDiscovered)
        // …unless discovery says that it lives there.
        #expect(try reason(refused, addresses: ["dynamic"], discovered: ["tcp://192.168.1.4:22001"]) == .connectionRefused(port: 22001))
        #expect(try reason(refused, addresses: ["tcp://203.0.113.5:22000"], discovered: ["tcp://192.168.1.4:22001"]) == .unknown, "discovery is switched off for it")
    }
    @Test func matchesAddressesWithoutPorts() throws {
        #expect(try reason(["tcp://box.example.com:22000": "connection refused"], addresses: ["tcp://box.example.com"]) == .connectionRefused(port: 22000))
    }
}

@Suite struct EventReplayTests {
    /// Runs a recorded transfer through the state machine, as sender and as receiver.
    @Test func followsARealTransferFromBothSides() throws {
        for (file, direction) in [("events-sender.jsonl", ActivityItem.Direction.outgoing), ("events-receiver.jsonl", .incoming)] {
            var state = DaemonState()
            var sawProgress = false
            for event in try Wire.events(file) {
                let refresh = state.apply(event)
                if refresh.contains(.folder("docs")), state.folders["docs"] == nil { state.folders["docs"] = try Wire.decode("{}") }
                sawProgress = sawProgress || state.downloads["docs"]?["big.bin"] != nil
            }
            #expect(state.folders["docs"]?.state == "idle")
            #expect(state.downloads["docs"]?.isEmpty ?? true, "nothing is in progress once the folder is idle")
            #expect(sawProgress == (direction == .incoming))
            #expect(Set(state.activity.map(\.path)) == ["a.txt", "big.bin", "sub/ünïcode.txt"], "folders that merely contain changes are left out")
            #expect(state.activity.allSatisfy { $0.direction == direction && $0.kind == .changed })
            #expect(state.activity.map(\.time) == state.activity.map(\.time).sorted(by: >))
        }
    }

    @Test func replayingTheBacklogOnlyAddsHistory() throws {
        var state = DaemonState()
        for event in try Wire.events("events-receiver.jsonl") { #expect(state.apply(event, isReplay: true).isEmpty) }
        #expect(state.folders.isEmpty && state.completion.isEmpty)
        #expect(state.activity.count == 3)
        for event in try Wire.events("events-receiver.jsonl") { _ = state.apply(event, isReplay: true) }
        #expect(state.activity.count == 3, "the same event twice is one entry")
    }

    @Test func aRetriedFailureIsListedOnce() throws {
        var state = DaemonState()
        for id in 1...3 {
            let event: SyncthingEvent = try Wire.decode(#"{"id":\#(id),"time":"2026-12-25T07:0\#(id):00Z","type":"ItemFinished","data":{"folder":"docs","item":"x.txt","type":"file","action":"update","error":"syncing: finishing: permission denied"}}"#)
            _ = state.apply(event)
        }
        #expect(state.activity.count == 1 && state.activity[0].kind == .failed && state.activity[0].message == "Permission denied.")
    }

    @Test func enteringAndLeavingErrorsRefreshesTheFolder() throws {
        var state = try Wire.healthy()
        let failed: SyncthingEvent = try Wire.decode(#"{"id":1,"time":"2026-12-25T07:02:36Z","type":"StateChanged","data":{"folder":"docs","from":"idle","to":"error","error":"folder path missing"}}"#)
        #expect(state.apply(failed) == [.folder("docs")])
        #expect(state.makeSnapshot(Wire.context()).status == .attention(count: 1))
        let recovered: SyncthingEvent = try Wire.decode(#"{"id":2,"time":"2026-12-25T07:03:36Z","type":"StateChanged","data":{"folder":"docs","from":"error","to":"idle"}}"#)
        #expect(state.apply(recovered) == [.folder("docs")])
        #expect(state.makeSnapshot(Wire.context()).status == .upToDate)
    }

    @Test func removedFoldersAreForgotten() throws {
        var state = try Wire.healthy()
        _ = state.adopt(try Wire.decode(#"{"folders":[],"devices":[{"deviceID":"\#(Wire.me)"},{"deviceID":"\#(Wire.server)"}],"options":{},"gui":{}}"#))
        #expect(state.folders.isEmpty && state.completion.isEmpty)
        #expect(state.adopt(try Wire.configuration()) == [.folder("docs")], "a new folder needs its status fetched")
    }

    @Test func activityLogOrdersDeduplicatesCapsAndPreservesValueSemantics() throws {
        var state = DaemonState()
        let total = DaemonState.activityLimit + 50
        for id in 1...total {
            let minute = (id / 60) % 60
            let second = id % 60
            let hour = (id / 3600) % 24
            let stamp = String(format: "2026-12-25T%02d:%02d:%02dZ", hour, minute, second)
            let event: SyncthingEvent = try Wire.decode(#"{"id":\#(id),"time":"\#(stamp)","type":"LocalChangeDetected","data":{"folder":"docs","path":"file-\#(id).txt","type":"file","action":"modified"}}"#)
            _ = state.apply(event)
        }
        #expect(state.activity.count == DaemonState.activityLimit)
        #expect(state.activity.first?.path == "file-\(total).txt")
        #expect(state.activity.last?.path == "file-51.txt")
        #expect(state.newestActivityID == state.activity.first?.id)
        #expect(state.activity.map(\.time) == state.activity.map(\.time).sorted(by: >))

        // Out-of-order tie breaks ahead of existing equal-timestamp item, and value copies stay isolated.
        let snapshotCopy = state
        let tieEvent: SyncthingEvent = try Wire.decode(#"{"id":99999,"time":"2026-12-25T00:34:10Z","type":"LocalChangeDetected","data":{"folder":"docs","path":"tie.txt","type":"file","action":"modified"}}"#)
        _ = state.apply(tieEvent)
        #expect(state.activity.count == DaemonState.activityLimit)
        #expect(state.activity.first?.path == "tie.txt")
        #expect(snapshotCopy.activity.first?.path == "file-\(total).txt")
    }
}
