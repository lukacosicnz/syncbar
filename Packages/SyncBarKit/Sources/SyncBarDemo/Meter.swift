import AppKit
import SwiftUI
@testable import SyncBarUI
import SyncCore

/// Measures what it costs to keep a window open while nobody does anything:
///
///     SyncBarDemo cost --only panel/syncing,settings/general@syncing,activity/remaining
///
/// This app is always there, so an animation that keeps the processor busy is a bug, however good it looks. Build with
/// `-c release -Xswiftc -enable-testing` for numbers that mean something: 100 % is one core.
enum Meter {
    static func main(_ arguments: [String]) -> Never {
        let names = arguments.firstIndex(of: "--only").map { arguments[$0 + 1].split(separator: ",").map(String.init) } ?? []
        NSApplication.shared.setActivationPolicy(.accessory)
        Task { @MainActor in
            for name in names {
                guard let shot = Stage.parse(name), case .one(let surface) = shot.subject else {
                    print("can't measure \(name)")
                    exit(1)
                }
                let share = await measure(surface, shot.scenario)
                print("\(name): \(share.formatted(.percent.precision(.fractionLength(1))))")
            }
            exit(0)
        }
        NSApplication.shared.run()
        exit(0)
    }

    private static func measure(_ surface: Camera.Surface, _ scenario: DemoScenario) async -> Double {
        let model = AppModel(service: DemoService(scenario, animated: true), snapshot: scenario.snapshot(), settings: AppSettings(), defaults: nil)
        model.start()
        let window = Camera.open(surface, model, dark: false)
        // macOS stops drawing what is covered. So the window lies above everything, but can't be seen or clicked.
        window.level = .floating
        window.alphaValue = 0.01
        window.ignoresMouseEvents = true
        window.setFrameTopLeftPoint(CGPoint(x: Camera.screen.visibleFrame.minX + 40, y: Camera.screen.visibleFrame.maxY - 40))
        window.orderFrontRegardless()
        defer { window.close() }
        try? await Task.sleep(for: .seconds(2))
        let start = (processor, ContinuousClock.now)
        try? await Task.sleep(for: .seconds(5))
        return (processor - start.0) / start.1.duration(to: .now)
    }

    /// The time all threads of this process have been busy so far.
    private static var processor: Duration {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return [usage.ru_utime, usage.ru_stime].reduce(.zero) { $0 + .seconds(Int($1.tv_sec)) + .microseconds(Int($1.tv_usec)) }
    }
}
