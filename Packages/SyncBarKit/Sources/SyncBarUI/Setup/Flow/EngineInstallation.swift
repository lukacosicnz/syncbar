import EngineKit
import Observation
import SyncCore

/// Gets Syncthing onto this Mac: looks for one that is already here, installs one if not.
@Observable
final class EngineInstallation {
    enum Phase: Equatable {
        case idle
        case installing(InstallStep)
        /// Nothing had to be installed; waiting for what is there.
        case starting
        case failed(InlineFailure)
    }

    private(set) var phase = Phase.idle
    /// A Syncthing that was here before SyncBar.
    private(set) var existing: ExistingEngine?
    private(set) var hasLooked = false
    /// Syncthing starts here for the first time, which makes macOS ask questions.
    private(set) var hasInstalled = false
    /// The user prefers a copy of SyncBar's own to the one that was found.
    var prefersOwnCopy = false

    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private var task: Task<Void, Never>?

    init(model: AppModel) { self.model = model }

    var isRunning: Bool {
        switch phase {
        case .installing, .starting: true
        case .idle, .failed: false
        }
    }

    /// Rough share of the whole installation. The download is nearly all of it.
    var progress: Double {
        guard case .installing(let step) = phase else { return 0 }
        return switch step {
        case .lookingUpRelease: 0.02
        case .downloading(let received, let total): 0.04 + (total > 0 ? 0.76 * min(1, Double(received) / Double(total)) : 0)
        case .verifying: 0.84
        case .installing: 0.9
        case .starting: 0.96
        }
    }

    func look() async {
        guard !hasLooked else { return }
        existing = await model.service.existingEngine()
        hasLooked = true
    }

    func install() {
        run(as: .installing(.lookingUpRelease)) {
            let steps = await self.model.service.installEngine()
            for try await step in steps { self.phase = .installing(step) }
            self.hasInstalled = true
            self.phase = .starting
        }
    }

    /// Starts what is already installed, whoever installed it.
    func start() { run(as: .starting) { try await self.model.service.startEngine() } }

    /// Another program sits on the port that Syncthing wants.
    func useAnotherPort() { run(as: .starting) { try await self.model.service.moveEngineToFreePort() } }

    func cancel() {
        task?.cancel()
        task = nil
        phase = .idle
    }

    /// The snapshot takes a moment to say that Syncthing is on its way. Until then the state from before would
    /// flash up again.
    private func untilNoticed() async {
        for _ in 0..<40 {
            switch model.snapshot.engine.phase {
            case .starting, .running: return
            default: try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func run(as first: Phase, _ work: @escaping () async throws -> Void) {
        guard task == nil else { return }
        phase = first
        task = Task {
            do {
                try await work()
                await untilNoticed()
                guard !Task.isCancelled else { return }
                phase = .idle
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                phase = .failed(InlineFailure(error))
            }
            task = nil
        }
    }
}
