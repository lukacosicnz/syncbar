import Foundation
import Observation
import SyncthingKit

/// The interface's single source of truth: the latest snapshot, the preferences, and a uniform way to
/// run actions that can fail.
@MainActor @Observable
public final class AppModel {
    public private(set) var snapshot: SyncSnapshot
    public var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            defaults?.save(settings)
            let settings = settings
            // All with the same priority, because a more urgent one could overtake those before it.
            Task(priority: .userInitiated) { [service] in await service.apply(settings) }
        }
    }
    /// The last action that failed, until dismissed or superseded.
    public var failure: ActionFailure?
    /// Actions in progress, for spinners and disabled buttons.
    public private(set) var running: Set<Activity> = []
    /// The same thing can be going on more than once.
    @ObservationIgnored private var runs: [Activity: Int] = [:]

    @ObservationIgnored public let service: any SyncService
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var updates: Task<Void, Never>?

    public struct ActionFailure: Identifiable, Equatable, Sendable {
        public let id = UUID()
        public var title: String
        public var message: String
        /// What was tried.
        var activity: Activity?
        public init(title: String, message: String) {
            self.title = title
            self.message = message
        }
    }

    public enum Activity: Hashable, Sendable {
        case pausing, engine, updating, scanning
        case folder(String)
        case server(DeviceID)
        case request(String)
        case other(String)
    }

    /// `defaults` is where preferences are kept; pass `nil` to keep them in memory only.
    public init(service: any SyncService, snapshot: SyncSnapshot = .init(), settings: AppSettings? = nil, defaults: UserDefaults?) {
        self.service = service
        self.snapshot = snapshot
        self.defaults = defaults
        self.settings = settings ?? defaults?.loadAppSettings() ?? AppSettings()
    }

    /// Starts following the service. Called once at launch.
    public func start() {
        guard updates == nil else { return }
        let settings = settings
        updates = Task { [weak self, service] in
            await service.apply(settings)
            for await snapshot in await service.snapshots() {
                guard let self else { return }
                if self.snapshot != snapshot { self.snapshot = snapshot }
            }
        }
    }

    public func isRunning(_ activity: Activity) -> Bool { running.contains(activity) }

    /// Runs an action, tracking progress and turning a failure into something the user can read.
    /// - Returns: whether it succeeded.
    @discardableResult
    public func perform(_ activity: Activity, failureTitle: String, _ action: @Sendable (any SyncService) async throws -> Void) async -> Bool {
        running.insert(activity)
        runs[activity, default: 0] += 1
        defer {
            runs[activity, default: 1] -= 1
            if runs[activity] == 0 { running.remove(activity) }
        }
        do {
            try await action(service)
            // It has worked after all.
            if failure?.activity == activity { failure = nil }
            return true
        } catch is CancellationError {
            return false
        } catch let result as PartialSuccess {
            fail(activity, result.title, result.message)
            return true
        } catch {
            fail(activity, failureTitle, Self.explanation(of: error))
            return false
        }
    }

    private func fail(_ activity: Activity, _ title: String, _ message: String) {
        var new = ActionFailure(title: title, message: message)
        new.activity = activity
        failure = new
    }

    /// What went wrong and, if the error knows, what to do about it.
    private static func explanation(of error: any Error) -> String {
        [error.localizedDescription, (error as? any LocalizedError)?.recoverySuggestion].compactMap(\.self).joined(separator: " ")
    }

    // MARK: Everyday actions

    public enum PauseLength: Hashable, Sendable, CaseIterable {
        case untilResumed, thirtyMinutes, oneHour, threeHours, untilTomorrow

        public var label: String {
            switch self {
            case .untilResumed: "Until I Resume"
            case .thirtyMinutes: "For 30 Minutes"
            case .oneHour: "For 1 Hour"
            case .threeHours: "For 3 Hours"
            case .untilTomorrow: "Until Tomorrow Morning"
            }
        }
        public func end(from now: Date = .now, calendar: Calendar = .current) -> Date? {
            switch self {
            case .untilResumed: nil
            case .thirtyMinutes: now.addingTimeInterval(1800)
            case .oneHour: now.addingTimeInterval(3600)
            case .threeHours: now.addingTimeInterval(3 * 3600)
            case .untilTomorrow: calendar.nextDate(after: now, matching: DateComponents(hour: 8), matchingPolicy: .nextTime)
            }
        }
    }

    public func pause(_ length: PauseLength = .untilResumed) async {
        await perform(.pausing, failureTitle: "Couldn’t pause syncing") { try await $0.pause(until: length.end()) }
    }
    public func resume() async {
        await perform(.pausing, failureTitle: "Couldn’t resume syncing") { try await $0.resume() }
    }
    public func startEngine() async {
        await perform(.engine, failureTitle: "Couldn’t start Syncthing") { try await $0.startEngine() }
    }
    public func stopEngine() async {
        await perform(.engine, failureTitle: "Couldn’t stop Syncthing") { try await $0.stopEngine() }
    }
    @discardableResult
    public func restartEngine() async -> Bool {
        await perform(.engine, failureTitle: "Couldn’t restart Syncthing") { try await $0.restartEngine() }
    }
    public func rescan(_ folderID: String? = nil) async {
        await perform(folderID.map(Activity.folder) ?? .scanning, failureTitle: "Couldn’t check for changes") { try await $0.rescan(folderID: folderID) }
    }

    /// The main button: start, resume or pause, whichever makes sense now.
    public enum PrimaryAction: Sendable, Equatable { case start, resume, pause, setUp, none }
    public var primaryAction: PrimaryAction {
        switch snapshot.status {
        case .checking, .starting, .stopping: .none
        case .setUp: .setUp
        case .stopped, .engineFailed: snapshot.engine.canStartAndStop ? .start : .none
        case .paused: .resume
        default: .pause
        }
    }
    public func performPrimaryAction() async {
        switch primaryAction {
        case .start: await startEngine()
        case .resume: await resume()
        case .pause: await pause()
        case .setUp, .none: break
        }
    }
}

/// Thrown by an action that has done what it was asked to, if something is left that the user should take care of.
public struct PartialSuccess: LocalizedError, Sendable, Equatable {
    /// What was done, or what wasn't.
    public var title: String
    public var message: String
    public init(title: String, message: String) {
        self.title = title
        self.message = message
    }
    public var errorDescription: String? { message }
}
