import Foundation
import SyncthingKit

/// Conditions of this Mac that preferences can react to.
public struct SystemConditions: Sendable, Equatable {
    public var isOnBattery = false
    public var isLowPowerMode = false
    public var isOffline = false
    /// Personal hotspot or another connection the system considers expensive.
    public var isExpensive = false
    /// Low Data Mode is on for the current network.
    public var isConstrained = false
    public init() {}
}

/// What this app has paused and why. Saved to disk: the daemon outlives the app, so after a crash the next
/// launch must still know which pauses were its own doing.
struct PauseRecord: Sendable, Equatable, Codable {
    enum Reason: String, Sendable, Codable { case user, battery, lowPowerMode, hotspot, lowDataMode }
    var reason: Reason
    var until: Date?
    /// Devices this app paused. Ones the user had paused individually are not in here and stay paused.
    var devices: [DeviceID]

    var isAutomatic: Bool { reason != .user }
    var state: PauseState {
        let reason: PauseState.Reason = switch reason {
        case .user: .user
        case .battery: .battery
        case .lowPowerMode: .lowPowerMode
        case .hotspot: .hotspot
        case .lowDataMode: .lowDataMode
        }
        return PauseState(reason: reason, until: until)
    }
}

/// Decides when to pause and resume by itself.
struct AutoPausePolicy: Sendable, Equatable {
    enum Decision: Equatable { case nothing, pause(PauseRecord.Reason), resume }

    /// Set when the user resumes during an automatic pause. The rule is then ignored until its condition
    /// has gone away once, otherwise it would pause again a second later.
    var overridden: Set<PauseRecord.Reason> = []

    static func reason(_ settings: AppSettings, _ conditions: SystemConditions, ignoring overridden: Set<PauseRecord.Reason> = []) -> PauseRecord.Reason? {
        var reasons: [PauseRecord.Reason] = []
        if settings.pausesOnBattery, conditions.isOnBattery { reasons.append(.battery) }
        if settings.pausesInLowPowerMode, conditions.isLowPowerMode { reasons.append(.lowPowerMode) }
        if settings.pausesInLowDataMode, conditions.isConstrained { reasons.append(.lowDataMode) }
        if settings.pausesOnHotspot, conditions.isExpensive { reasons.append(.hotspot) }
        return reasons.first { !overridden.contains($0) }
    }

    mutating func decide(settings: AppSettings, conditions: SystemConditions, record: PauseRecord?, now: Date) -> Decision {
        var active: Set<PauseRecord.Reason> = []
        if conditions.isOnBattery { active.insert(.battery) }
        if conditions.isLowPowerMode { active.insert(.lowPowerMode) }
        if conditions.isConstrained { active.insert(.lowDataMode) }
        if conditions.isExpensive { active.insert(.hotspot) }
        overridden.formIntersection(active)

        let reason = Self.reason(settings, conditions, ignoring: overridden)
        guard let record else { return reason.map(Decision.pause) ?? .nothing }
        if record.isAutomatic {
            if let reason { return reason == record.reason ? .nothing : .pause(reason) }
            return .resume
        }
        // A rule that applies by now takes over. Resuming first would let everything sync for a moment.
        if let until = record.until, until <= now { return reason.map(Decision.pause) ?? .resume }
        return .nothing
    }

    /// The user pressed Resume while `record` was in effect.
    mutating func userResumed(from record: PauseRecord?, settings: AppSettings, conditions: SystemConditions) {
        while let reason = Self.reason(settings, conditions, ignoring: overridden) { overridden.insert(reason) }
        if let record, record.isAutomatic { overridden.insert(record.reason) }
    }
}
