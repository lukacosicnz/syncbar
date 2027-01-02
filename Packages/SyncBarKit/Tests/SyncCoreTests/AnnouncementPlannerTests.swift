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

    @Test func announcesGitHandoffAttentionAndWithdrawsWhenResolved() {
        func snapshot(phases: [(String, GitHandoffStatus.Phase, String)], paused: Bool = false) -> SyncSnapshot {
            var snap = calm
            snap.gitHandoffs = phases.map { path, phase, msg in
                GitHandoffStatus(handoff: GitHandoff(folderID: "projects", serverID: DemoScenario.serverID, path: path),
                                 phase: phase, message: msg, checkedAt: start)
            }
            if paused { snap.pause = PauseState(reason: .user) }
            return snap
        }

        let blocked = snapshot(phases: [("api", .blocked, "Both devices changed on “main”.")])
        let ready = snapshot(phases: [("api", .ready, "All matched.")])
        var planner = AnnouncementPlanner()
        #expect(planner.update(blocked, settings: everything, isWatching: false, now: start).show.isEmpty)
        #expect(planner.update(blocked, settings: everything, isWatching: false, now: start + 10).show.isEmpty)
        let shown = planner.update(blocked, settings: everything, isWatching: false, now: start + 25)
        #expect(shown.show.count == 1)
        #expect(shown.show.first?.id == "git-handoff:projects")
        #expect(shown.show.first?.title == "Git Handoff blocked in “api”")
        #expect(shown.show.first?.destination == .gitHandoff)
        #expect(shown.show.first?.folderID == "projects")

        let cleared = planner.update(ready, settings: everything, isWatching: false, now: start + 40)
        #expect(cleared.withdraw == ["git-handoff:projects"])

        // Quiet while watching.
        var watchingPlanner = AnnouncementPlanner()
        #expect(play([(0, blocked), (25, blocked)], watching: true, planner: &watchingPlanner) == [])

        // Quiet while paused.
        let paused = snapshot(phases: [("api", .blocked, "Paused")], paused: true)
        var pausedPlanner = AnnouncementPlanner()
        #expect(play([(0, paused), (30, paused)], planner: &pausedPlanner) == [])

        // Multiple repos needing attention aggregate into one folder notification.
        let multi = snapshot(phases: [("api", .blocked, "Blocked"), ("web", .review, "Needs review")])
        var multiPlanner = AnnouncementPlanner()
        #expect(play([(0, multi), (25, multi)], planner: &multiPlanner) == ["2 repositories need attention in Projects"])
    }

    @Test func gitHandoffNotificationsSurviveCheckingAndTrackReposIndependently() throws {
        func snapshot(phases: [(String, GitHandoffStatus.Phase, String, Int)],
                      offline: Bool = false, folderPaused: Bool = false, serverPaused: Bool = false) -> SyncSnapshot {
            var snap = calm
            snap.isMacOffline = offline
            if folderPaused, let idx = snap.folders.firstIndex(where: { $0.id == "projects" }) {
                snap.folders[idx].isPaused = true
            }
            if serverPaused, let idx = snap.servers.firstIndex(where: { $0.id == DemoScenario.serverID }) {
                snap.servers[idx].link = .paused
            }
            snap.gitHandoffs = phases.map { path, phase, msg, reviewCount in
                let dummyCheckpoint = GitCheckpoint(revision: .init(branch: "main", commit: "11111111"), index: "idx")
                let reviews = (0..<reviewCount).map { i in
                    GitBranchReview(name: "b\(i)", kind: .divergent, localTip: "aaaa", remoteTip: "bbbb",
                                    destination: nil, localIdentity: "l", remoteIdentity: "r",
                                    checkpoint: dummyCheckpoint, files: "f")
                }
                return GitHandoffStatus(handoff: GitHandoff(folderID: "projects", serverID: DemoScenario.serverID, path: path),
                                        phase: phase, message: msg, checkedAt: start, reviews: reviews)
            }
            return snap
        }

        let apiBlocked = snapshot(phases: [("api", .blocked, "Blocked", 0)])
        let apiChecking = snapshot(phases: [("api", .checking, "Checking…", 0)])
        let apiReady = snapshot(phases: [("api", .ready, "Ready", 0)])
        let webBlocked = snapshot(phases: [("api", .ready, "Ready", 0), ("web", .blocked, "Blocked", 0)])

        var planner = AnnouncementPlanner()
        // Transient .checking during patience does not reset the 20s timer.
        #expect(planner.update(apiBlocked, settings: everything, isWatching: false, now: start).show.isEmpty)
        #expect(planner.update(apiChecking, settings: everything, isWatching: false, now: start + 10).isEmpty)
        let shown = planner.update(apiBlocked, settings: everything, isWatching: false, now: start + 25)
        #expect(shown.show.map(\.title) == ["Git Handoff blocked in “api”"])

        // Transient .checking while standing does NOT withdraw the notification.
        #expect(planner.update(apiChecking, settings: everything, isWatching: false, now: start + 35).isEmpty)
        #expect(planner.update(apiBlocked, settings: everything, isWatching: false, now: start + 37).isEmpty)

        // Fixing api withdraws the folder banner; a different repo (web) blocking soon after still notifies.
        let cleared = planner.update(apiReady, settings: everything, isWatching: false, now: start + 50)
        #expect(cleared.withdraw == ["git-handoff:projects"])
        #expect(planner.update(webBlocked, settings: everything, isWatching: false, now: start + 100).show.isEmpty)
        let webShown = planner.update(webBlocked, settings: everything, isWatching: false, now: start + 125)
        #expect(webShown.show.map(\.title) == ["Git Handoff blocked in “web”"])

        // Pluralized branch review title + escalation from .review -> .blocked.
        let twoBranches = snapshot(phases: [("api", .review, "2 inactive branches need review.", 2)])
        var escPlanner = AnnouncementPlanner()
        #expect(play([(0, twoBranches), (25, twoBranches)], planner: &escPlanner) == ["2 Git branches need review in “api”"])
        #expect(play([(30, apiBlocked), (55, apiBlocked)], planner: &escPlanner) == ["Git Handoff blocked in “api”"])

        // Codable persistence preserves standing state across relaunches.
        var restored = try JSONDecoder().decode(AnnouncementPlanner.self, from: JSONEncoder().encode(escPlanner))
        #expect(restored == escPlanner)
        #expect(play([(70, apiBlocked), (100, apiBlocked)], planner: &restored) == [])

        // Quiet when Mac is offline, folder is paused, or server is paused.
        for gated in [
            snapshot(phases: [("api", .blocked, "Blocked", 0)], offline: true),
            snapshot(phases: [("api", .blocked, "Blocked", 0)], folderPaused: true),
            snapshot(phases: [("api", .blocked, "Blocked", 0)], serverPaused: true),
        ] {
            var p = AnnouncementPlanner()
            #expect(play([(0, gated), (30, gated)], planner: &p) == [])
        }
    }
}
