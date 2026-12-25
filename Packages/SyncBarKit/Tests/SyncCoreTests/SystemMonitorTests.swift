import Foundation
import Testing
@testable import SyncCore

@MainActor @Suite struct SystemMonitorTests {
    /// The system calls it through a bare pointer, so it must not be gone while it's registered, nor stay forever.
    @Test func livesExactlyAsLongAsSomebodyListens() async throws {
        weak var monitor: SystemMonitor?
        func listen() -> Task<Int, Never> {
            let new = SystemMonitor(), events = new.events()
            monitor = new
            return Task {
                var count = 0
                for await _ in events { count += 1 }
                return count
            }
        }
        let listening = listen()
        try await Task.sleep(for: .milliseconds(300))
        #expect(monitor != nil)
        listening.cancel()
        #expect(await listening.value > 0, "the conditions at the start")
        for _ in 0..<100 where monitor != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(monitor == nil)
    }
}
