import Foundation
import SyncthingKit

/// Preferences that belong to this app. Everything about syncing itself lives in Syncthing's own
/// configuration, where it stays valid without the app.
public struct AppSettings: Codable, Sendable, Equatable {
    public enum MenuBarStyle: String, Codable, Sendable, CaseIterable {
        case icon, iconAndSpeed, iconAndProgress
    }

    public struct Notifications: Codable, Sendable, Equatable {
        public var problems = true
        public var serverOffline = true
        public var requests = true
        public var conflicts = true
        public var finished = false
        public init() {}

        public init(from decoder: any Decoder) throws {
            let c = try LenientContainer(decoder, keyedBy: CodingKeys.self), fallback = Self()
            problems = c.read(.problems, fallback.problems)
            serverOffline = c.read(.serverOffline, fallback.serverOffline)
            requests = c.read(.requests, fallback.requests)
            conflicts = c.read(.conflicts, fallback.conflicts)
            finished = c.read(.finished, fallback.finished)
        }
    }

    /// Lower speed limits that can be switched on by hand or by the clock.
    public struct SlowMode: Codable, Sendable, Equatable {
        public struct Schedule: Codable, Sendable, Equatable {
            /// Minutes after midnight. An end before the start wraps past midnight.
            public var start = 9 * 60
            public var end = 17 * 60
            public var weekdaysOnly = true
            public init() {}

            public init(from decoder: any Decoder) throws {
                let c = try LenientContainer(decoder, keyedBy: CodingKeys.self), fallback = Self()
                start = c.read(.start, fallback.start)
                end = c.read(.end, fallback.end)
                weekdaysOnly = c.read(.weekdaysOnly, fallback.weekdaysOnly)
            }
        }
        public var isOn = false
        /// 1 and 0.5 MB/s, in the KiB/s that Syncthing counts in.
        public var limits = SpeedLimits(download: 977, upload: 488)
        public var usesSchedule = false
        public var schedule = Schedule()
        public init() {}

        public init(from decoder: any Decoder) throws {
            let c = try LenientContainer(decoder, keyedBy: CodingKeys.self), fallback = Self()
            isOn = c.read(.isOn, fallback.isOn)
            limits = c.read(.limits, fallback.limits)
            usesSchedule = c.read(.usesSchedule, fallback.usesSchedule)
            schedule = c.read(.schedule, fallback.schedule)
        }

        public func isActive(at date: Date, calendar: Calendar = .current) -> Bool {
            if isOn { return true }
            guard usesSchedule, schedule.start != schedule.end else { return false }
            let parts = calendar.dateComponents([.hour, .minute], from: date)
            let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            let wraps = schedule.end < schedule.start
            let isInside = wraps ? minute >= schedule.start || minute < schedule.end : minute >= schedule.start && minute < schedule.end
            guard isInside, schedule.weekdaysOnly else { return isInside }
            // After midnight, a wrapping window still belongs to the day it started on.
            let startedOn = wraps && minute < schedule.end ? calendar.date(byAdding: .day, value: -1, to: date) ?? date : date
            return !calendar.isDateInWeekend(startedOn)
        }
    }

    /// An instance the user looks after themselves, reached by address and API key.
    public struct OwnEngine: Codable, Sendable, Equatable {
        public var address: String
        public var apiKey: String
        public init(address: String = "http://127.0.0.1:8384", apiKey: String = "") {
            self.address = address
            self.apiKey = apiKey
        }
        public var endpoint: SyncthingEndpoint? {
            let text = address.trimmingCharacters(in: .whitespaces)
            guard let url = URL(string: text.contains("://") ? text : "http://" + text), url.host() != nil,
                  ["http", "https"].contains(url.scheme) else { return nil }
            return SyncthingEndpoint(url: url, apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    public var menuBarStyle = MenuBarStyle.icon
    public var showsSpeedInBits = false
    public var pausesOnBattery = false
    public var pausesInLowPowerMode = false
    public var pausesOnHotspot = false
    /// Low Data Mode is itself an explicit request to use less, so it is honoured by default.
    public var pausesInLowDataMode = true
    public var keepsMacAwake = false
    /// The limits to go back to when slow mode ends.
    public var normalLimits: SpeedLimits?
    public var slowMode = SlowMode()
    public var notifications = Notifications()
    public var ownEngine: OwnEngine?
    public var hasFinishedSetup = false

    public init() {}

    public init(from decoder: any Decoder) throws {
        let c = try LenientContainer(decoder, keyedBy: CodingKeys.self), fallback = Self()
        menuBarStyle = c.read(.menuBarStyle, fallback.menuBarStyle)
        showsSpeedInBits = c.read(.showsSpeedInBits, fallback.showsSpeedInBits)
        pausesOnBattery = c.read(.pausesOnBattery, fallback.pausesOnBattery)
        pausesInLowPowerMode = c.read(.pausesInLowPowerMode, fallback.pausesInLowPowerMode)
        pausesOnHotspot = c.read(.pausesOnHotspot, fallback.pausesOnHotspot)
        pausesInLowDataMode = c.read(.pausesInLowDataMode, fallback.pausesInLowDataMode)
        keepsMacAwake = c.read(.keepsMacAwake, fallback.keepsMacAwake)
        normalLimits = c.read(.normalLimits, nil)
        slowMode = c.read(.slowMode, fallback.slowMode)
        notifications = c.read(.notifications, fallback.notifications)
        ownEngine = c.read(.ownEngine, nil)
        hasFinishedSetup = c.read(.hasFinishedSetup, fallback.hasFinishedSetup)
    }
}

/// Decodes key by key, so adding a setting, or one unreadable value, never resets the others.
private struct LenientContainer<Key: CodingKey> {
    private let container: KeyedDecodingContainer<Key>
    init(_ decoder: any Decoder, keyedBy type: Key.Type) throws { container = try decoder.container(keyedBy: type) }

    func read<T: Decodable>(_ key: Key, _ fallback: T) -> T { (try? container.decodeIfPresent(T.self, forKey: key)) ?? fallback }
    func read<T: Decodable>(_ key: Key, _ fallback: T?) -> T? { (try? container.decodeIfPresent(T.self, forKey: key)) ?? fallback }
}

extension UserDefaults {
    private static let settingsKey = "settings"
    public func loadAppSettings() -> AppSettings {
        data(forKey: Self.settingsKey).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) } ?? AppSettings()
    }
    public func save(_ settings: AppSettings) {
        if let data = try? JSONEncoder().encode(settings) { set(data, forKey: Self.settingsKey) }
    }
}
