import Foundation
import SyncthingKit
import Testing
@testable import SyncCore

struct AnnouncementPlannerTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let everything: AppSettings.Notifications = {
        var settings = AppSettings.Notifications()
        settings.finished = true
        return settings
    }()

    /// Runs the planner over `(seconds, snapshot)` pairs and collects what it shows, by title.
    private func play(_ steps: [(Double, SyncSnapshot)], settings: AppSettings.Notifications? = nil, watching: Bool = false, planner: inout AnnouncementPlanner) -> [String] {
        steps.flatMap { planner.update($0.1, settings: settings ?? everything, isWatching: watching, now: start + $0.0).show.map(\.title) }
    }

    private var calm: SyncSnapshot { DemoScenario.upToDate.snapshot(now: start) }
    private var troubled: SyncSnapshot { DemoScenario.problems.snapshot(now: start) }

    @Test func announcesAProblemOnceItLasts() {
        var planner = AnnouncementPlanner()
        #expect(play([(0, troubled), (10, troubled)], planner: &planner) == [])
        #expect(play([(25, troubled)], planner: &planner).count == troubled.importantProblems.count)
        #expect(play([(60, troubled), (9 * 3600, troubled)], planner: &planner) == [])
    }

    @Test func forgetsAShortHiccup() {
        var planner = AnnouncementPlanner()
        #expect(play([(0, troubled), (15, calm), (16, troubled), (30, troubled), (31, calm)], planner: &planner) == [])
    }

    /// Syncthing restarts, after an update for example. The user hasn't seen the notice yet.
    @Test func aRestartDoesNotTakeNoticesBack() {
        var planner = AnnouncementPlanner()
        _ = play([(0, troubled), (25, troubled)], planner: &planner)
        for status in [OverallStatus.stopping, .starting] {
            var restarting = SyncSnapshot()
            restarting.status = status
            #expect(planner.update(restarting, settings: everything, isWatching: false, now: start + 30).isEmpty)
        }
        #expect(planner.update(troubled, settings: everything, isWatching: false, now: start + 35).isEmpty)
    }

    @Test func takesANoticeBackWhenItIsSolved() {
        var planner = AnnouncementPlanner()
        _ = play([(0, troubled), (25, troubled)], planner: &planner)
        let plan = planner.update(calm, settings: everything, isWatching: false, now: start + 40)
        #expect(Set(plan.withdraw) == Set(troubled.importantProblems.map(\.id)))
        // Back within the hour: the user knows about this one.
        #expect(play([(100, troubled), (160, troubled)], planner: &planner) == [])
        #expect(!play([(8 * 3600, calm), (8 * 3600 + 1, troubled), (8 * 3600 + 30, troubled)], planner: &planner).isEmpty)
    }

    @Test func staysQuietWhileSomeoneIsLooking() {
        var planner = AnnouncementPlanner()
        #expect(play([(0, troubled), (25, troubled)], watching: true, planner: &planner) == [])
        #expect(play([(60, troubled)], planner: &planner) == [])
    }

    @Test func remembersAcrossLaunches() throws {
        var planner = AnnouncementPlanner()
        _ = play([(0, troubled), (25, troubled)], planner: &planner)
        var next = try JSONDecoder().decode(AnnouncementPlanner.self, from: JSONEncoder().encode(planner))
        #expect(next == planner)
        var checking = SyncSnapshot()
        checking.status = .checking
        // The first look at a daemon that hasn't answered yet says nothing about the problem.
        #expect(next.update(checking, settings: everything, isWatching: false, now: start + 100).isEmpty)
        #expect(play([(101, troubled), (150, troubled)], planner: &next) == [])
    }

    @Test func reportsAnOfflineServerOnlyWhenChangesWait() {
        let offline = DemoScenario.serverOffline.snapshot(now: start)
        var planner = AnnouncementPlanner()
        #expect(play([(0, offline), (14 * 60, offline)], planner: &planner) == [])
        #expect(play([(15 * 60, offline)], planner: &planner) == ["homeserver is offline"])

        var nothingWaits = offline
        for index in nothingWaits.servers.indices { nothingWaits.servers[index].pendingItems = 0 }
        planner = AnnouncementPlanner()
        #expect(play([(0, nothingWaits), (3600, nothingWaits)], planner: &planner) == [])

        var away = offline
        away.isMacOffline = true
        planner = AnnouncementPlanner()
        #expect(play([(0, away), (3600, away)], planner: &planner) == [])
    }

    @Test func announcesRequestsRightAway() {
        let asking = DemoScenario.requests.snapshot(now: start)
        var planner = AnnouncementPlanner()
        #expect(play([(0, asking), (3, asking)], planner: &planner).count == asking.requests.count)
    }

    @Test func gathersConflictsIntoOneNotice() {
        func snapshot(_ paths: [(String, Double)]) -> SyncSnapshot {
            var snapshot = calm
            snapshot.activity = paths.map { ActivityItem(id: $0.0, time: start + $0.1, folderID: "docs", folderName: "Documents", path: $0.0, direction: .incoming, kind: .conflict) }
            return snapshot
        }
        let first = ("Plans/Budget.sync-conflict-20261225-101500-MITNKHL.numbers", 60.0), second = ("Notes.sync-conflict-20261225-101600-MITNKHL.md", 90.0)
        var planner = AnnouncementPlanner()
        #expect(play([(0, snapshot([("Old.sync-conflict-20261201-101500-MITNKHL.txt", -500)]))], planner: &planner) == [])
        #expect(play([(61, snapshot([first]))], planner: &planner) == ["“Budget.numbers” was changed in two places"])
        #expect(play([(62, snapshot([first]))], planner: &planner) == [])
        #expect(play([(95, snapshot([first, second]))], planner: &planner) == ["“Notes.md” was changed in two places"])
        let git = ("api/.git/refs/stash.sync-conflict-20261225-101600-MITNKHL", 100.0)
        #expect(play([(102, snapshot([first, second, git]))], planner: &planner) == ["Git data needs attention"])
    }

    @Test func celebratesOnlyBigTransfers() {
        var big = DemoScenario.syncing.snapshot(now: start)
        big.status = .syncing
        var planner = AnnouncementPlanner()
        #expect(play([(0, big), (5, calm)], planner: &planner) == ["Everything is up to date"])

        var small = big
        (small.transfer.downloadRemaining, small.transfer.uploadRemaining) = (4000, 0)
        planner = AnnouncementPlanner()
        #expect(play([(0, small), (5, calm)], planner: &planner) == [])
        // Small files that took a long time are news too, even with interruptions.
        #expect(play([(10, small), (60, DemoScenario.serverOffline.snapshot(now: start)), (200, small), (201, calm)], planner: &planner) == ["Everything is up to date"])
    }

    @Test func respectsTheSettings() {
        var silent = AppSettings.Notifications()
        (silent.problems, silent.serverOffline, silent.requests, silent.conflicts, silent.finished) = (false, false, false, false, false)
        var planner = AnnouncementPlanner()
        let steps = DemoScenario.allCases.flatMap { scenario in [(0.0, scenario.snapshot(now: start)), (3600.0, scenario.snapshot(now: start))] }
        #expect(play(steps, settings: silent, planner: &planner) == [])
    }
}
