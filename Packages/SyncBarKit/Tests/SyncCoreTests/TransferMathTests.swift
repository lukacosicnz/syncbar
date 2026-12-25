import Foundation
import Testing
@testable import SyncCore

private let start = Date(timeIntervalSince1970: 1_800_000_000)

@Suite struct RateMeterTests {
    @Test func settlesOnASteadySpeed() {
        var meter = RateMeter()
        for second in 0...30 { meter.add(received: Int64(second) * 5_000_000, sent: Int64(second) * 100_000, at: start + Double(second)) }
        #expect(abs(meter.download - 5_000_000) < 10_000)
        #expect(abs(meter.upload - 100_000) < 1_000)
    }
    @Test func neverGoesNegativeWhenCountersRestart() {
        var meter = RateMeter()
        meter.add(received: 9_000_000, sent: 9_000_000, at: start)
        meter.add(received: 1_000, sent: 0, at: start + 1)
        #expect(meter.download >= 0 && meter.upload >= 0 && meter.lastDelta == (0, 0))
    }
    /// An action and the sampler can ask within the same moment.
    @Test func twoSamplesAtOnceLoseNothing() {
        var meter = RateMeter()
        for second in 0...30 {
            meter.add(received: Int64(second) * 5_000_000, sent: 0, at: start + Double(second))
            meter.add(received: Int64(second) * 5_000_000 + 200_000, sent: 0, at: start + Double(second) + 0.04)
        }
        #expect(abs(meter.download - 5_000_000) < 10_000)
    }
    @Test func aClockThatIsSetBackIsNoTrouble() {
        var meter = RateMeter()
        for second in 0...30 { meter.add(received: Int64(second) * 5_000_000, sent: 0, at: start + Double(second)) }
        for second in 31...60 { meter.add(received: Int64(second) * 5_000_000, sent: 0, at: start - 3600 + Double(second)) }
        #expect(abs(meter.download - 5_000_000) < 10_000)
        #expect(meter.history.map(\.time) == meter.history.map(\.time).sorted() && meter.history.count == 29)
    }
    @Test func ignoresTheAverageAcrossSleep() {
        var meter = RateMeter()
        meter.add(received: 0, sent: 0, at: start)
        meter.add(received: 5_000_000, sent: 0, at: start + 1)
        meter.add(received: 900_000_000, sent: 0, at: start + 7200)
        #expect(meter.download == 0)
        #expect(meter.lastDelta.download == 895_000_000, "the traffic still counts towards the day's total")
    }
    @Test func fallsToExactlyZeroAndForgetsOldHistory() {
        var meter = RateMeter()
        for second in 0...300 { meter.add(received: min(Int64(second), 5) * 1_000_000, sent: 0, at: start + Double(second)) }
        #expect(meter.download == 0)
        #expect(meter.history.isEmpty, "nothing has moved for two minutes")
        meter.add(received: 9_000_000, sent: 0, at: start + 301)
        #expect(meter.history.map(\.download) == [0, 4_000_000])
    }
    /// 28 MB to one server in six seconds, as recorded. Half a minute later, a speed still stood next to "Up to date".
    @Test func theSpeedEndsWithTheTransfer() {
        func speed(_ seconds: Int, after isDone: Bool) -> Double {
            var meter = RateMeter()
            for second in 0...(6 + seconds) {
                meter.add(received: 0, sent: Int64(min(second, 6)) * 4_700_000, at: start + Double(second), isWorking: second <= 6 || !isDone)
            }
            return meter.upload
        }
        #expect(speed(0, after: true) > 3_000_000)
        #expect(speed(3, after: true) == 0)
        #expect(speed(3, after: false) > 1_000_000, "a gap between two big blocks isn't the end")
        #expect(speed(14, after: false) > 100_000, "which is why the average alone lags behind")
    }
    @Test func trafficWithoutATransferIsStillShown() {
        var meter = RateMeter()
        for second in 0...30 { meter.add(received: Int64(second) * 80_000, sent: 0, at: start + Double(second), isWorking: false) }
        #expect(abs(meter.download - 80_000) < 1_000)
    }
    @Test func messagesThatKeepAConnectionAliveAreNoTraffic() {
        var meter = RateMeter()
        for second in 0...300 { meter.add(received: Int64(second) * 60, sent: Int64(second) * 60, at: start + Double(second)) }
        #expect(meter.download == 0 && meter.upload == 0 && meter.history.isEmpty)
        #expect(meter.lastDelta == (60, 60), "but they count")
    }
}

@Suite struct UploadEstimatorTests {
    /// Numbers recorded from a real transfer: Syncthing reported 14,680,064 bytes needed throughout.
    @Test func progressesWhileSyncthingReportsNothing() {
        var estimator = UploadEstimator()
        let sent: [Int64] = [25_705_774, 28_589_666, 31_211_386, 34_095_289, 36_848_111]
        let left = sent.enumerated().map { estimator.remaining(for: "server", need: 14_680_064, sent: $1, at: start + Double($0)) }
        #expect(left == left.sorted(by: >) && Set(left).count == left.count)
        #expect(left.first == 14_680_064 && left.allSatisfy { $0 > 0 })
    }
    @Test func onlyThePeerDecidesWhenItIsDone() {
        var estimator = UploadEstimator()
        _ = estimator.remaining(for: "a", need: 10_000_000, sent: 0, at: start)
        #expect(estimator.remaining(for: "a", need: 10_000_000, sent: 50_000_000, at: start + 5) == 200_000)
        #expect(estimator.remaining(for: "a", need: 0, sent: 50_000_000, at: start + 6) == 0)
    }
    @Test func aDroppedConnectionDoesNotRewindProgress() {
        var estimator = UploadEstimator()
        _ = estimator.remaining(for: "a", need: 10_000_000, sent: 50_000_000, at: start)
        #expect(estimator.remaining(for: "a", need: 10_000_000, sent: 56_000_000, at: start + 1) == 4_000_000)
        #expect(estimator.remaining(for: "a", need: 10_000_000, sent: 1_000_000, at: start + 2) == 4_000_000)
        #expect(estimator.remaining(for: "a", need: 10_000_000, sent: 2_000_000, at: start + 3) == 3_000_000)
    }
    /// The server says every five seconds what it was still missing about a second ago.
    @Test func aLateReportDoesNotTurnBackProgress() {
        var estimator = UploadEstimator()
        var left: [Int64] = []
        for second in 0...100 {
            let missing = 900_000_000 - Int64(max(0, second / 5 * 5 - 1)) * 8_000_000
            left.append(estimator.remaining(for: "a", need: missing, sent: Int64(second) * 8_000_000, at: start + Double(second)))
        }
        #expect(left == left.sorted(by: >))
        #expect(abs(left[100] - 100_000_000) < 10_000_000)
    }
    @Test func believesThePeerInTheEnd() {
        var estimator = UploadEstimator()
        _ = estimator.remaining(for: "a", need: 100_000_000, sent: 0, at: start)
        // All of it was sent, but it arrived damaged and most of it has to be sent again.
        #expect(estimator.remaining(for: "a", need: 100_000_000, sent: 100_000_000, at: start + 10) == 2_000_000)
        #expect(!estimator.isGuessing)
        #expect(estimator.remaining(for: "a", need: 100_000_000, sent: 110_000_000, at: start + 11) == 2_000_000)
        #expect(estimator.isGuessing)
        var left: Int64 = 0
        for second in 12...90 { left = estimator.remaining(for: "a", need: 80_000_000, sent: 110_000_000, at: start + Double(second)) }
        #expect(abs(left - 80_000_000) < 1_000_000)
    }
    @Test func doesNotGuessForever() {
        var estimator = UploadEstimator()
        _ = estimator.remaining(for: "a", need: 100_000_000, sent: 0, at: start)
        _ = estimator.remaining(for: "a", need: 100_000_000, sent: 110_000_000, at: start + 10)
        estimator.forget(except: ["a", "b"])
        #expect(estimator.isGuessing)
        estimator.forget(except: ["b"])
        #expect(!estimator.isGuessing, "that server has been removed")
    }
    @Test func newFilesCountAtOnce() {
        var estimator = UploadEstimator()
        _ = estimator.remaining(for: "a", need: 10_000_000, sent: 0, at: start)
        #expect(estimator.remaining(for: "a", need: 10_000_000, sent: 5_000_000, at: start + 1) == 5_000_000)
        #expect(estimator.remaining(for: "a", need: 60_000_000, sent: 5_000_000, at: start + 1) == 55_000_000)
    }
    /// The messages around 38 bytes are bigger than the 38 bytes.
    @Test func doesNotEstimateTinyAmounts() {
        var estimator = UploadEstimator()
        for second in 0...30 { #expect(estimator.remaining(for: "a", need: 38, sent: Int64(second) * 500, at: start + Double(second)) == 38) }
    }
    @Test func peersAreIndependent() {
        var estimator = UploadEstimator()
        _ = estimator.remaining(for: "a", need: 10_000_000, sent: 0, at: start)
        #expect(estimator.remaining(for: "b", need: 10_000_000, sent: 9_000_000, at: start) == 10_000_000)
    }
}

extension JobTracker {
    /// Work of a single kind.
    fileprivate mutating func update(bytes: Int64, items: Int, networkRate: Double, isConnected: Bool, isInterrupted: Bool = false, now: Date) -> Report {
        update(["all": Lane(bytes: bytes, rate: networkRate)], items: items, networkRate: networkRate, isConnected: isConnected, isInterrupted: isInterrupted, now: now)
    }
}

@Suite struct JobTrackerTests {
    /// Recorded when a folder was shared with one more server: nothing but lists went back and forth at first.
    @Test func doesNotGuessBeforeAnythingHasMoved() {
        var job = JobTracker()
        for second in 0...12 {
            let report = job.update(bytes: 11_300_000 - Int64(second) * 2000, items: 46, networkRate: 7000, isConnected: true, now: start + Double(second))
            #expect(report.timeRemaining == nil)
        }
        #expect(job.update(bytes: 9_000_000, items: 40, networkRate: 2_000_000, isConnected: true, now: start + 13).timeRemaining != nil)
    }
    @Test func measuresTheBatchAndEstimatesTheRest() throws {
        var job = JobTracker()
        var report = JobTracker.Report()
        for second in 0...50 { // 100 MB at 1 MB/s
            report = job.update(bytes: 100_000_000 - Int64(second) * 1_000_000, items: 10, networkRate: 1_000_000, isConnected: true, now: start + Double(second))
        }
        #expect(abs(try #require(report.progress) - 0.5) < 0.001)
        #expect(abs(try #require(report.timeRemaining) - 50) < 2)
    }
    @Test func waitsBeforeEstimating() {
        var job = JobTracker()
        _ = job.update(bytes: 1_000_000, items: 1, networkRate: 0, isConnected: true, now: start)
        #expect(job.update(bytes: 900_000, items: 1, networkRate: 100_000, isConnected: true, now: start + 1).timeRemaining == nil)
    }
    @Test func moreWorkExtendsTheBatchInsteadOfGoingBackwards() throws {
        var job = JobTracker()
        _ = job.update(bytes: 10_000_000, items: 1, networkRate: 0, isConnected: true, now: start)
        _ = job.update(bytes: 5_000_000, items: 1, networkRate: 0, isConnected: true, now: start + 1)
        let progress = try #require(job.update(bytes: 15_000_000, items: 2, networkRate: 0, isConnected: true, now: start + 2).progress)
        #expect(abs(progress - 0.25) < 0.001, "5 of 20 MB are done")
    }
    @Test func hasNoPercentageForAFewBytes() {
        var job = JobTracker()
        #expect(job.update(bytes: 38, items: 2, networkRate: 0, isConnected: true, now: start) == JobTracker.Report(isActive: true))
        #expect(job.update(bytes: 3, items: 1, networkRate: 0, isConnected: true, now: start + 1).progress == nil)
        #expect(job.update(bytes: 40_000_000, items: 2, networkRate: 0, isConnected: true, now: start + 2).progress != nil, "until a big file joins them")
    }
    @Test func saysWhenItIsTheOtherSidesTurn() {
        var job = JobTracker()
        for second in 0...10 { #expect(!job.update(bytes: 5_000_000, items: 3, networkRate: 20, isConnected: true, now: start + Double(second)).isWaiting) }
        #expect(job.update(bytes: 5_000_000, items: 3, networkRate: 20, isConnected: true, now: start + 11).isWaiting)
        #expect(!job.update(bytes: 5_000_000, items: 3, networkRate: 500_000, isConnected: true, now: start + 12).isWaiting)
    }
    @Test func noticesAStallButNotWhileOffline() {
        for isConnected in [true, false] {
            var job = JobTracker()
            var report = JobTracker.Report()
            for second in stride(from: 0, through: 200, by: 5) {
                report = job.update(bytes: 1_000, items: 1, networkRate: 0, isConnected: isConnected, now: start + Double(second))
            }
            #expect(report.isStalled == isConnected)
            #expect(report.timeRemaining == nil)
        }
    }
    @Test func sleepIsNotAStall() {
        var job = JobTracker()
        _ = job.update(bytes: 1_000, items: 1, networkRate: 0, isConnected: true, now: start)
        #expect(!job.update(bytes: 1_000, items: 1, networkRate: 0, isConnected: true, now: start + 9000).isStalled)
    }
    @Test func aClockThatIsSetBackIsNoStandstill() {
        var job = JobTracker(), report = JobTracker.Report()
        for second in 0...60 {
            let time = second < 30 ? start + Double(second) : start - 3600 + Double(second)
            report = job.update(bytes: 100_000_000 - Int64(second) * 1_000_000, items: 10, networkRate: 1_000_000, isConnected: true, now: time)
        }
        #expect(report.timeRemaining != nil && !report.isWaiting)
        for second in 61...75 { report = job.update(bytes: 40_000_000, items: 10, networkRate: 0, isConnected: true, now: start - 3600 + Double(second)) }
        #expect(report.isWaiting)
    }
    @Test func startsOverAfterAPauseInTheWork() {
        var job = JobTracker()
        _ = job.update(bytes: 10_000_000, items: 1, networkRate: 0, isConnected: true, now: start)
        _ = job.update(bytes: 0, items: 0, networkRate: 0, isConnected: true, now: start + 1)
        _ = job.update(bytes: 0, items: 0, networkRate: 0, isConnected: true, now: start + 6)
        #expect(job.update(bytes: 7_000_000, items: 1, networkRate: 0, isConnected: true, now: start + 7).progress == 0)
    }
    @Test func countsItemsWhenThereAreNoBytes() throws {
        var job = JobTracker()
        _ = job.update(bytes: 0, items: 10, networkRate: 0, isConnected: true, now: start)
        #expect(abs(try #require(job.update(bytes: 0, items: 4, networkRate: 0, isConnected: true, now: start + 1).progress) - 0.6) < 0.001)
    }
    @Test func doesNotFallBackWhenOnlyDeletionsAreLeft() {
        var job = JobTracker(), shown: [Double] = []
        for second in 0...10 {
            shown.append(job.update(bytes: Int64(100_000_000 - second * 10_000_000), items: 3000 + (10 - second) * 2, networkRate: 10_000_000, isConnected: true, now: start + Double(second)).progress ?? -1)
        }
        #expect(shown == shown.sorted() && shown.last == 1)
    }
    @Test func goesOnWhereItWasInterrupted() throws {
        var job = JobTracker()
        for second in 0...60 { _ = job.update(bytes: Int64(100_000_000 - second * 1_000_000), items: 20, networkRate: 1_000_000, isConnected: true, now: start + Double(second)) }
        for second in 61...600 { #expect(!job.update(bytes: 0, items: 0, networkRate: 0, isConnected: false, isInterrupted: true, now: start + Double(second)).isActive) }
        let report = job.update(bytes: 40_000_000, items: 8, networkRate: 0, isConnected: true, now: start + 601)
        #expect(abs(try #require(report.progress) - 0.6) < 0.001)
        #expect(!report.isWaiting && !report.isStalled, "the time without the server doesn't count")
    }
    /// 100 GB come in at 50 MB/s, and 10 GB go out at 1 MB/s.
    @Test func theSlowestDirectionDecides() throws {
        var job = JobTracker(), report = JobTracker.Report()
        for second in 0...60 {
            report = job.update(["download": .init(bytes: 100_000_000_000 - Int64(second) * 50_000_000, rate: 50_000_000), "box": .init(bytes: 10_000_000_000 - Int64(second) * 1_000_000, rate: 1_000_000)],
                                items: 100, networkRate: 51_000_000, isConnected: true, now: start + Double(second))
        }
        #expect(abs(try #require(report.timeRemaining) - 9_940) < 100)
        // One that hasn't begun can't be judged, unless it's too small to matter.
        #expect(job.update(["download": .init(bytes: 97_000_000_000, rate: 50_000_000), "attic": .init(bytes: 10_000_000_000, rate: 0)], items: 100, networkRate: 50_000_000, isConnected: true, now: start + 61).timeRemaining == nil)
        #expect(job.update(["download": .init(bytes: 96_950_000_000, rate: 50_000_000), "attic": .init(bytes: 1_000_000, rate: 0)], items: 100, networkRate: 50_000_000, isConnected: true, now: start + 62).timeRemaining != nil)
    }
}
