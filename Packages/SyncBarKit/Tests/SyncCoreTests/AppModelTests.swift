import Foundation
import Testing
@testable import SyncCore

@MainActor @Suite struct AppModelTests {
    /// Two buttons can be about the same folder.
    @Test func isBusyUntilTheLastOfTwoActionsIsDone() async throws {
        let model = AppModel(service: DemoService(.upToDate), defaults: nil)
        let long = Task { await model.perform(.folder("a"), failureTitle: "") { _ in try await Task.sleep(for: .milliseconds(600)) } }
        try await waitUntil("it has begun") { await model.isRunning(.folder("a")) }
        await model.perform(.folder("a"), failureTitle: "") { _ in }
        #expect(model.isRunning(.folder("a")) && !model.isRunning(.folder("b")))
        _ = await long.value
        #expect(!model.isRunning(.folder("a")))
    }
}
