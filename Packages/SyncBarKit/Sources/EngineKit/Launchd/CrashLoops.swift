import Foundation
import Synchronization

/// Which agents were seen failing a moment ago, by label.
///
/// `LaunchAgent` is a plain value that gets created anew all the time, so what the last look found out has
/// to be remembered here.
enum CrashLoops {
    /// Syncthing notices whatever keeps it from starting within a second or so.
    static let longestAttempt: TimeInterval = 3
    /// Two attempts are ten seconds apart. After three missed ones the memory is worthless.
    private static let memory: Duration = .seconds(30)
    private static let seen = Mutex<[String: ContinuousClock.Instant]>([:])

    static func note(_ label: String) { seen.withLock { $0[label] = .now } }
    static func forget(_ label: String) { seen.withLock { $0[label] = nil } }
    static func contains(_ label: String) -> Bool {
        seen.withLock { $0[label].map { $0.duration(to: .now) < memory } ?? false }
    }
}
