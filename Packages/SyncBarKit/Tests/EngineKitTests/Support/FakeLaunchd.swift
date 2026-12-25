import Foundation
import Synchronization
@testable import EngineKit

/// Answers `launchctl` the way launchd was seen to behave on macOS 27.2, without starting anything.
final class FakeLaunchd: Sendable {
    struct Job {
        var pid: pid_t?
        var runs = 1
        /// As in launchctl's output: `last exit code = 1`.
        var lastExit = "last exit code = (never exited)"
        /// While it shuts down: how often `print` still finds it.
        var remainingLooks: Int?
    }

    struct State {
        var job: Job?
        var isDisabled = false { didSet { wasEverDisabled = true } }
        /// launchd only lists the jobs somebody has enabled or disabled before.
        var wasEverDisabled = false
        var isBlocked = false
        /// macOS says that an agent is switched off only once launchd has tried to load it.
        var isBlockedAfterLoading = false
        /// How a newly started daemon ends, or `nil` if it stays up.
        var exit: String?
        /// The plist lacks RunAtLoad.
        var waitsForKickstart = false
        /// How long shutting down takes, in looks.
        var shutdownLooks = 3
        /// Results `bootstrap` has up its sleeve before it behaves.
        var bootstrapFailures: [Int32] = []
        var age: TimeInterval = 3600
        var nextPID: pid_t = 500
        var calls: [String] = []
        var pauses = 0
    }

    let state = Mutex(State())
    let label: String

    init(label: String = "test.\(UUID().uuidString)", _ prepare: (inout State) -> Void = { _ in }) {
        self.label = label
        state.withLock { prepare(&$0) }
    }

    /// What launchctl was told to do, without the questions (`print`) and without the job's name.
    var calls: [String] { state.withLock { $0.calls } }
    var isLoaded: Bool { state.withLock { $0.job != nil } }
    var isDisabled: Bool { state.withLock { $0.isDisabled } }

    var launchd: Launchd {
        Launchd(
            run: { [self] command in state.withLock { answer(command.arguments, &$0) } },
            isBlocked: { [self] _ in state.withLock { $0.isBlocked } },
            age: { [self] _ in state.withLock { $0.age } },
            pause: { [self] _ in state.withLock { $0.pauses += 1 } })
    }

    func agent(plist: URL, log: URL? = nil) -> LaunchAgent {
        LaunchAgent(label: label, plist: plist, log: log.map(EngineLog.init), launchd: launchd)
    }

    private func answer(_ arguments: [String], _ state: inout State) -> Command.Output {
        let verb = arguments.first ?? ""
        if !verb.hasPrefix("print") { state.calls.append(arguments.filter { !$0.contains("/") && $0 != label }.joined(separator: " ")) }
        let unknown = Command.Output(status: 113, text: PrintOutput.unknownJob)
        switch verb {
        case "print":
            if let looks = state.job?.remainingLooks {
                if looks <= 0 { state.job = nil } else { state.job?.remainingLooks = looks - 1 }
            }
            guard let job = state.job else { return unknown }
            let name = job.remainingLooks != nil ? "SIGTERMed" : job.pid != nil ? "running" : job.lastExit.hasSuffix(" 0") || job.lastExit.contains("never") ? "not running" : "spawn scheduled"
            return .init(status: 0, text: PrintOutput.job(state: name, details: "\truns = \(job.runs)\n" + (job.pid.map { "\tpid = \($0)\n" } ?? "") + "\t\(job.lastExit)"))
        case "print-disabled":
            let own = state.wasEverDisabled ? "\t\t\"\(label)\" => \(state.isDisabled ? "disabled" : "enabled")\n" : ""
            return .init(status: 0, text: "\n\tdisabled services = {\n\t\t\"com.example.other\" => disabled\n\(own)\t\t\"com.example.third\" => enabled\n\t}\n")
        case "enable":
            state.isDisabled = false
            return .init(status: 0, text: "")
        case "disable":
            state.isDisabled = true
            return .init(status: 0, text: "")
        case "bootstrap":
            let failure = Command.Output(status: 5, text: "Bootstrap failed: 5: Input/output error\nTry re-running the command as root for richer errors.\n")
            if !state.bootstrapFailures.isEmpty {
                let status = state.bootstrapFailures.removeFirst()
                return .init(status: status, text: status == 5 ? failure.text : "Bootstrap failed: \(status): Operation now in progress\n")
            }
            // The one error for everything: already loaded, still shutting down, or disabled.
            if state.job != nil || state.isDisabled { return failure }
            if state.isBlocked || state.isBlockedAfterLoading {
                state.isBlocked = true
                return .init(status: 0, text: "") // Claims success and does nothing.
            }
            state.job = state.waitsForKickstart ? Job() : started(&state, runs: 1)
            return .init(status: 0, text: "")
        case "bootout":
            guard let job = state.job else { return .init(status: 3, text: "Boot-out failed: 3: No such process\n") }
            if job.remainingLooks != nil { return .init(status: 36, text: "Boot-out failed: 36: Operation now in progress\n") }
            state.job?.remainingLooks = job.pid == nil ? 0 : state.shutdownLooks
            return .init(status: 0, text: "")
        case "kickstart":
            guard let job = state.job else { return unknown }
            // Accepted, and forgotten.
            if job.remainingLooks != nil { return .init(status: 0, text: "") }
            if job.pid == nil || arguments.contains("-k") {
                state.job = started(&state, runs: job.runs + 1)
                state.job?.lastExit = "last exit code = 0"
            }
            return .init(status: 0, text: "")
        default:
            return .init(status: 64, text: "Unrecognized subcommand: \(verb)")
        }
    }

    private func started(_ state: inout State, runs: Int) -> Job {
        if let exit = state.exit { return Job(pid: nil, runs: runs, lastExit: exit) }
        state.nextPID += 1
        return Job(pid: state.nextPID, runs: runs)
    }
}
