import Foundation

/// Keeps the headline from flickering.
///
/// Saving a file makes Syncthing scan for a fraction of a second, and small files transfer faster than the
/// eye can follow. A scan is only announced once it has lasted a moment, and a sync stays visible long
/// enough to be noticed.
struct StatusSmoother: Sendable {
    private static let scanDelay: TimeInterval = 1.5
    private static let minimumSync: TimeInterval = 1.5

    private var scanningSince: Date?
    private var syncingSince: Date?
    private var shown: OverallStatus?

    /// - Parameter isRoutine: Whether a scan is one of those that happen all the time. Others are announced at once.
    /// - Returns: the status to show, and when to look again if it is being held back.
    mutating func smooth(_ status: OverallStatus, isRoutine: Bool = true, now: Date) -> (status: OverallStatus, recheckAfter: TimeInterval?) {
        var result = status
        var recheck: TimeInterval?

        if status == .scanning {
            let since = scanningSince ?? now
            scanningSince = since
            let elapsed = now.timeIntervalSince(since)
            // Not if the clock has been set back, or it would take until then.
            if shown == .upToDate, isRoutine, (0..<Self.scanDelay).contains(elapsed) {
                result = .upToDate
                recheck = Self.scanDelay - elapsed
            }
        } else {
            scanningSince = nil
        }

        if status == .syncing {
            syncingSince = syncingSince ?? now
        } else if let since = syncingSince {
            let elapsed = now.timeIntervalSince(since)
            // Only good news may wait. A problem or a pause is shown at once.
            if status == .upToDate || status == .scanning, (0..<Self.minimumSync).contains(elapsed) {
                result = .syncing
                recheck = Self.minimumSync - elapsed
            } else {
                syncingSince = nil
            }
        }

        shown = result
        return (result, recheck)
    }
}
