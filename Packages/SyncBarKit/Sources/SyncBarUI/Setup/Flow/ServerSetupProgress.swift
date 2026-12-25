import ServerSetup

/// One run of the setup over SSH, put together from the events reported so far.
struct ServerSetupProgress: Equatable {
    enum State: Equatable {
        case waiting
        case running
        case done(detail: String?)
        case failed
    }

    private var states: [ServerSetupStep: State] = [:]
    /// Things worth knowing that didn't stop the setup. They stay visible until the end.
    private(set) var warnings: [String] = []
    private(set) var log: [String] = []

    /// Enough to see what happened, without keeping a chatty download forever.
    private static let logLimit = 1000

    func state(of step: ServerSetupStep) -> State { states[step] ?? .waiting }

    var finishedShare: Double {
        let finished = ServerSetupStep.allCases.filter { if case .done = state(of: $0) { true } else { false } }.count
        return Double(finished) / Double(ServerSetupStep.allCases.count)
    }

    mutating func apply(_ event: ServerSetupEvent) {
        switch event {
        case .began(let step): states[step] = .running
        case .finished(let step, let detail): states[step] = .done(detail: detail)
        case .warning(let text): if !warnings.contains(text) { warnings.append(text) }
        case .log(let line):
            log.append(line)
            if log.count > Self.logLimit { log.removeFirst(log.count - Self.logLimit) }
        case .completed: break
        }
    }

    /// Marks the step that was under way, so the checklist shows where it went wrong.
    mutating func stop() {
        for (step, state) in states where state == .running { states[step] = .failed }
    }
}
