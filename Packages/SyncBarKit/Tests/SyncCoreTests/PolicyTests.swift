import Foundation
import SyncthingKit
import Testing
@testable import SyncCore

private let now = Date(timeIntervalSince1970: 1_798_200_000)

@Suite struct AutoPauseTests {
    private var settings: AppSettings { var s = AppSettings(); s.pausesOnBattery = true; s.pausesOnHotspot = true; return s }
    private func conditions(battery: Bool = false, hotspot: Bool = false) -> SystemConditions { var c = SystemConditions(); c.isOnBattery = battery; c.isExpensive = hotspot; return c }
    private func record(_ reason: PauseRecord.Reason, until: Date? = nil) -> PauseRecord { PauseRecord(reason: reason, until: until, devices: []) }

    @Test func pausesAndResumesWithTheCondition() {
        var policy = AutoPausePolicy()
        #expect(policy.decide(settings: settings, conditions: conditions(battery: true), record: nil, now: now) == .pause(.battery))
        #expect(policy.decide(settings: settings, conditions: conditions(battery: true), record: record(.battery), now: now) == .nothing)
        #expect(policy.decide(settings: settings, conditions: conditions(), record: record(.battery), now: now) == .resume)
        #expect(policy.decide(settings: AppSettings(), conditions: conditions(battery: true), record: nil, now: now) == .nothing, "off by default")
    }
    @Test func neverUndoesAPauseTheUserMade() {
        var policy = AutoPausePolicy()
        #expect(policy.decide(settings: settings, conditions: conditions(), record: record(.user), now: now) == .nothing)
        #expect(policy.decide(settings: settings, conditions: conditions(battery: true), record: record(.user), now: now) == .nothing)
        #expect(policy.decide(settings: settings, conditions: conditions(), record: record(.user, until: now + 1), now: now) == .nothing)
        #expect(policy.decide(settings: settings, conditions: conditions(), record: record(.user, until: now), now: now) == .resume)
    }
    @Test func aPauseThatIsOverMakesWayForARule() {
        var policy = AutoPausePolicy()
        #expect(policy.decide(settings: settings, conditions: conditions(battery: true), record: record(.user, until: now), now: now) == .pause(.battery))
        policy.userResumed(from: nil, settings: settings, conditions: conditions(battery: true))
        #expect(policy.decide(settings: settings, conditions: conditions(battery: true), record: record(.user, until: now), now: now) == .resume, "unless the user doesn't want it to")
    }
    @Test func resumingByHandSticksUntilTheConditionPasses() {
        var policy = AutoPausePolicy()
        policy.userResumed(from: record(.battery), settings: settings, conditions: conditions(battery: true))
        #expect(policy.decide(settings: settings, conditions: conditions(battery: true), record: nil, now: now) == .nothing)
        #expect(policy.decide(settings: settings, conditions: conditions(), record: nil, now: now) == .nothing)
        #expect(policy.decide(settings: settings, conditions: conditions(battery: true), record: nil, now: now) == .pause(.battery), "unplugging again is a new situation")
    }
    @Test func switchesReasonWhenOneOfTwoEnds() {
        var policy = AutoPausePolicy()
        #expect(policy.decide(settings: settings, conditions: conditions(battery: false, hotspot: true), record: record(.battery), now: now) == .pause(.hotspot))
    }
    @Test func turningTheSettingOffResumes() {
        var policy = AutoPausePolicy()
        #expect(policy.decide(settings: AppSettings(), conditions: conditions(battery: true), record: record(.battery), now: now) == .resume)
    }
}

@Suite struct SlowModeTests {
    private var utc: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = .gmt; return c }
    private func at(_ text: String) throws -> Date { try Date(text, strategy: .iso8601) }
    private func mode(_ start: Int, _ end: Int, weekdays: Bool) -> AppSettings.SlowMode {
        var mode = AppSettings.SlowMode()
        mode.usesSchedule = true
        mode.schedule.start = start * 60
        mode.schedule.end = end * 60
        mode.schedule.weekdaysOnly = weekdays
        return mode
    }
    @Test func daytime() throws { // 2026-12-25 is a Friday
        let office = mode(9, 17, weekdays: true)
        #expect(office.isActive(at: try at("2026-12-25T09:00:00Z"), calendar: utc))
        #expect(!office.isActive(at: try at("2026-12-25T17:00:00Z"), calendar: utc))
        #expect(!office.isActive(at: try at("2026-12-26T10:00:00Z"), calendar: utc))
    }
    @Test func pastMidnight() throws {
        let night = mode(22, 6, weekdays: true)
        #expect(night.isActive(at: try at("2026-12-25T23:00:00Z"), calendar: utc))
        #expect(night.isActive(at: try at("2026-12-26T05:00:00Z"), calendar: utc), "Saturday morning still belongs to Friday night")
        #expect(!night.isActive(at: try at("2026-12-26T23:00:00Z"), calendar: utc))
        #expect(!night.isActive(at: try at("2026-12-25T12:00:00Z"), calendar: utc))
    }
    @Test func theSwitchWinsAndAnEmptyScheduleNeverApplies() throws {
        var manual = AppSettings.SlowMode()
        manual.isOn = true
        #expect(manual.isActive(at: now))
        #expect(!mode(9, 9, weekdays: false).isActive(at: now))
    }
}

@Suite struct TrafficLedgerTests {
    private var utc: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = .gmt; return c }
    @Test func countsTrafficThatHappenedWhileTheAppWasClosed() throws {
        var ledger = TrafficLedger()
        ledger.record(run: "a", received: 1000, sent: 10, at: now, calendar: utc)
        let restored = try JSONDecoder().decode(TrafficLedger.self, from: JSONEncoder().encode(ledger))
        ledger = restored
        ledger.record(run: "a", received: 5000, sent: 60, at: now + 60, calendar: utc)
        #expect(ledger.today(now, calendar: utc).download == 5000 && ledger.today(now, calendar: utc).upload == 60)
    }
    @Test func startsFromZeroWithANewRun() {
        var ledger = TrafficLedger()
        ledger.record(run: "a", received: 9000, sent: 0, at: now, calendar: utc)
        ledger.record(run: "b", received: 500, sent: 0, at: now, calendar: utc)
        #expect(ledger.today(now, calendar: utc).download == 9500)
    }
    @Test func whatHappenedBeforeIsNotToday() {
        var ledger = TrafficLedger()
        ledger.record(run: "a", startedAt: now - 9 * 86_400, received: 400_000, sent: 7, at: now, calendar: utc)
        #expect(ledger.today(now, calendar: utc) == TrafficDay(day: "2026-12-25", download: 0, upload: 0))
        ledger.record(run: "a", startedAt: now - 9 * 86_400, received: 400_500, sent: 7, at: now + 60, calendar: utc)
        #expect(ledger.today(now, calendar: utc).download == 500)
        var fresh = TrafficLedger()
        fresh.record(run: "a", startedAt: now - 60, received: 300, sent: 0, at: now, calendar: utc)
        #expect(fresh.today(now, calendar: utc).download == 300)
    }

    /// The user looks after another Syncthing as well, which has been running all day.
    @Test func switchingToAnotherSyncthingAndBackCountsNothingTwice() {
        var ledger = TrafficLedger()
        ledger.record(run: "a", startedAt: now - 600, received: 1000, sent: 0, at: now, calendar: utc)
        ledger.expectAnotherRun()
        ledger.record(run: "b", startedAt: now - 9 * 86_400, received: 900_000, sent: 0, at: now + 60, calendar: utc)
        ledger.record(run: "b", startedAt: now - 9 * 86_400, received: 900_050, sent: 0, at: now + 120, calendar: utc)
        ledger.expectAnotherRun()
        ledger.record(run: "a", startedAt: now - 600, received: 1500, sent: 0, at: now + 180, calendar: utc)
        ledger.record(run: "a", startedAt: now - 600, received: 1600, sent: 0, at: now + 240, calendar: utc)
        #expect(ledger.today(now, calendar: utc).download == 1150)
    }

    @Test func aDayThatComesBackGoesOn() throws {
        var auckland = utc, angeles = utc
        auckland.timeZone = try #require(TimeZone(identifier: "Pacific/Auckland"))
        angeles.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        var ledger = TrafficLedger()
        ledger.record(run: "a", received: 0, sent: 0, at: now - 86_400, calendar: auckland)
        for (hours, received) in [(-20.0, 5000), (0, 6000)] { ledger.record(run: "a", received: Int64(received), sent: 0, at: now + hours * 3600, calendar: auckland) }
        let days = ledger.days.map(\.day)
        ledger.record(run: "a", received: 6500, sent: 0, at: now + 600, calendar: angeles)
        #expect(ledger.days.map(\.day) == days && days == days.sorted())
        #expect(ledger.today(now + 600, calendar: angeles).download == 5500)
    }

    @Test func splitsDaysAndFillsGaps() {
        var ledger = TrafficLedger()
        ledger.record(run: "a", received: 100, sent: 0, at: now - 2 * 86_400, calendar: utc)
        ledger.record(run: "a", received: 300, sent: 0, at: now, calendar: utc)
        #expect(ledger.history(days: 3, until: now, calendar: utc).map(\.download) == [100, 0, 200])
    }
}

@Suite struct SessionStoreTests {
    /// It can hold the only copy of a password.
    @Test func keepsWhatItCanReadAndKeepsItPrivate() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "store-\(UUID().uuidString)"), file = folder.appending(path: "session.json")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SessionStore(file: file)
        var memory = SessionMemory()
        memory.formerPasswords = ["docs": "horse battery"]
        memory.traffic.record(run: "a", received: 5, sent: 6, at: now)
        #expect(store.save(memory) && store.load() == memory)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.posixPermissions] as? Int == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) == ["session.json"])

        // From a version that saved something differently.
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json["traffic"] = "none"
        json["directShares"] = nil
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        #expect(store.load().formerPasswords == ["docs": "horse battery"] && store.load().traffic == TrafficLedger())
    }

    @Test func backgroundSavesFlushCleanly() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "store-bg-\(UUID().uuidString)"), file = folder.appending(path: "session.json")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SessionStore(file: file)
        var memory = SessionMemory()
        memory.formerPasswords = ["notes": "correct horse"]
        let items = [ActivityItem(id: "1", time: now, folderID: "notes", folderName: "Notes", path: "a.md", direction: .outgoing, kind: .changed, isDirectory: false)]
        store.saveInBackground(memory: memory, activity: items)
        store.flush()
        #expect(store.load() == memory)
        #expect(store.loadActivity() == items)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.posixPermissions] as? Int == 0o600)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) == ["session.json", "activity.json"])
    }
}

@Suite struct ConflictTreeScannerTests {
    @Test func findsConflictsWithoutFullTreeDecode() throws {
        let empty = Data("[]".utf8)
        #expect(try SyncSession.conflictPaths(inJSON: empty).isEmpty)

        let clean = Data(#"[{"name":"Docs","children":[{"name":"readme.md","size":12}]}]"#.utf8)
        #expect(try SyncSession.conflictPaths(inJSON: clean).isEmpty)

        let nested = Data(#"""
        [
          {"modTime":"2026-12-25T10:15:00Z","name":"root.sync-conflict-20261225-101500-CLV65TA.txt","size":5,"children":null},
          {"name":"Dir.sync-conflict-20261225-101500-CLV65TA","children":[]},
          {"name":"Notes","children":[
            {"name":"plain.md","size":10},
            {"name":"Sub","children":[
              {"name":"\"Quoted\" ü.sync-conflict-20261225-101500-CLV65TA.md","size":20,"extra":{"nested":[1,true,false,null]}}
            ]}
          ]}
        ]
        """#.utf8)
        let scanned = try SyncSession.conflictPaths(inJSON: nested)
        let decoded = try SyncSession.conflictPaths(in: JSONDecoder().decode([TreeEntry].self, from: nested))
        #expect(scanned == decoded)
        #expect(scanned == [
            "root.sync-conflict-20261225-101500-CLV65TA.txt",
            "Notes/Sub/\"Quoted\" ü.sync-conflict-20261225-101500-CLV65TA.md",
        ])
    }

    @Test func fallsBackWhenChildrenPrecedesNameAndThrowsOnMalformedJSON() throws {
        let reordered = Data(#"[{"children":[{"name":"a.sync-conflict-20261225-101500-CLV65TA.txt"}],"name":"Notes"}]"#.utf8)
        #expect(try SyncSession.conflictPaths(inJSON: reordered) == ["Notes/a.sync-conflict-20261225-101500-CLV65TA.txt"])

        #expect(throws: (any Error).self) { _ = try SyncSession.conflictPaths(inJSON: Data("{not json".utf8)) }
        #expect(throws: (any Error).self) { _ = try SyncSession.conflictPaths(inJSON: Data(#"[{"name":"a.sync-conflict-20261225-101500-CLV65TA.txt""#.utf8)) }
    }
}

@Suite struct FormattingTests {
    @Test(arguments: [(4.0, "a few seconds"), (45, "less than a minute"), (170, "about 3 min"), (3599, "about 1 hr"), (3600, "about 1 hr"),
                      (7980, "about 2 hr 15 min"), (86_300, "about a day"), (259_200, "about 3 days"), (7_776_000, "more than a month")] as [(Double, String)])
    func remainingTimeIsCoarse(_ seconds: Double, _ text: String) { #expect(Format.remaining(seconds) == text) }

    @Test func ratesInBothUnits() {
        #expect(Format.rate(12_500_000, inBits: true) == "100 Mbit/s")
        #expect(Format.rate(150_000, inBits: true) == "1.2 Mbit/s")
        #expect(Format.rate(200) == "0 KB/s")
        #expect(Format.rate(-5) == "0 KB/s")
    }
    @Test(arguments: [(2.31, 3, "2.3/3 GB"), (2, 30.03, "2.0/30 GB"), (11.96, 31.2, "12.0/31.2 GB"), (0, 1, "0.0/1 GB"), (0.4, 0.93, "410/952 MB")] as [(Double, Double, String)])
    func memoryInUse(_ used: Double, _ total: Double, _ text: String) {
        let gigabyte = Double(1 << 30)
        #expect(Format.memory(Int64(used * gigabyte), of: Int64(total * gigabyte)) == text)
    }
    @Test func progressNeverClaimsToBeDoneEarly() {
        var snapshot = DemoScenario.syncing.snapshot()
        snapshot.transfer.progress = 0.9999
        #expect(snapshot.headline == "Syncing 99%")
    }
    @Test func parsesConflictNames() throws {
        let parsed = try #require(ConflictedFile.parse("Notes/Ideas.sync-conflict-20261225-101500-CLV65TA.md"))
        #expect(parsed.original == "Notes/Ideas.md" && parsed.deviceShort == "CLV65TA" && parsed.date != nil)
        #expect(ConflictedFile.parse("Makefile.sync-conflict-20261225-101500-CLV65TA")?.original == "Makefile")
        #expect(ConflictedFile.parse("Notes/Ideas.md") == nil)
        #expect(ConflictedFile.parse("Notes/.sync-conflict-20261225-101500-CLV65TA.zshrc")?.original == "Notes/.zshrc")
        #expect(ConflictedFile.parse("Notes/foo.sync-conflict-20261225-101500-CLV65TA.")?.original == "Notes/foo.")
        // What's left of these isn't the name of a file but of the folder, or the one above.
        for name in [".sync-conflict-20261225-101500-CLV65TA.", ".sync-conflict-20261225-101500-CLV65TA", "..sync-conflict-20261225-101500-CLV65TA", "..sync-conflict-20261225-101500-CLV65TA."] {
            #expect(ConflictedFile.parse(name) == nil && ConflictedFile.parse("Notes/" + name) == nil)
        }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = .autoupdatingCurrent
        let expectedDate = gregorian.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 10, minute: 15, second: 0))
        #expect(parsed.date == expectedDate)
        #expect(ConflictedFile.parse("Notes/Ideas.sync-conflict-20260230-101500-CLV65TA.md")?.date == nil)
        #expect(ConflictedFile.parse("Notes/Ideas.sync-conflict-20261301-101500-CLV65TA.md")?.date == nil)
    }
    @Test func everyDemoStateHasWords() {
        for scenario in DemoScenario.allCases {
            let snapshot = scenario.snapshot()
            #expect(!snapshot.headline.isEmpty && !snapshot.detail().isEmpty, "\(scenario)")
            for problem in snapshot.problems { #expect(!problem.title.isEmpty && !problem.message.isEmpty) }
        }
    }
}

@Suite struct StatusSmootherTests {
    private let start = Date(timeIntervalSince1970: 1_798_200_000)

    @Test func aQuickScanIsNotMentioned() {
        var smoother = StatusSmoother()
        #expect(smoother.smooth(.upToDate, now: start).status == .upToDate)
        let held = smoother.smooth(.scanning, now: start + 10)
        #expect(held.status == .upToDate)
        #expect(held.recheckAfter == 1.5)
        #expect(smoother.smooth(.upToDate, now: start + 10.4).status == .upToDate)
        // A new scan gets the full delay again.
        #expect(smoother.smooth(.scanning, now: start + 11.8).status == .upToDate)
        #expect(smoother.smooth(.scanning, now: start + 13.4).status == .scanning)
    }
    @Test func theFirstLookAtAFolderIs() {
        var smoother = StatusSmoother()
        _ = smoother.smooth(.upToDate, now: start)
        #expect(smoother.smooth(.scanning, isRoutine: false, now: start + 10).status == .scanning)
    }
    @Test func aQuickSyncIsShownLongEnoughToBeNoticed() {
        var smoother = StatusSmoother()
        _ = smoother.smooth(.upToDate, now: start)
        #expect(smoother.smooth(.syncing, now: start + 1).status == .syncing)
        #expect(smoother.smooth(.upToDate, now: start + 1.2).status == .syncing)
        #expect(smoother.smooth(.upToDate, now: start + 2.6).status == .upToDate)
    }
    @Test func doesNotWaitForAClockThatWasSetBack() {
        var smoother = StatusSmoother()
        _ = smoother.smooth(.syncing, now: start)
        #expect(smoother.smooth(.upToDate, now: start - 3600).status == .upToDate)
        _ = smoother.smooth(.scanning, now: start)
        #expect(smoother.smooth(.scanning, now: start - 3600).recheckAfter == nil)
    }

    @Test func badNewsAndPausesDoNotWait() {
        var smoother = StatusSmoother()
        _ = smoother.smooth(.syncing, now: start)
        #expect(smoother.smooth(.serverOffline, now: start + 0.1).status == .serverOffline)
        _ = smoother.smooth(.syncing, now: start + 1)
        #expect(smoother.smooth(.paused(PauseState(reason: .user)), now: start + 1.1).status == .paused(PauseState(reason: .user)))
    }
}
