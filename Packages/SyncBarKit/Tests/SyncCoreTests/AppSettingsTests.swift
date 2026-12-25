import Foundation
import SyncthingKit
import Testing
@testable import SyncCore

/// Settings outlive versions of the app, in both directions.
struct AppSettingsTests {
    private func decode(_ json: String) throws -> AppSettings { try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8)) }

    @Test func missingSettingsHaveTheirDefaults() throws {
        #expect(try decode("{}") == AppSettings())
        let some = try decode(#"{"pausesOnBattery":true,"slowMode":{"isOn":true},"notifications":{"conflicts":false}}"#)
        #expect(some.pausesOnBattery && some.slowMode.isOn && !some.notifications.conflicts)
        #expect(some.slowMode.limits == AppSettings().slowMode.limits)
        #expect(some.notifications.problems)
    }

    @Test func oneUnreadableValueSparesTheOthers() throws {
        let odd = try decode(#"{"menuBarStyle":"fromTheFuture","hasFinishedSetup":true,"slowMode":"on","keepsMacAwake":"yes","notifications":{"problems":7,"finished":true},"somethingNew":[1]}"#)
        var expected = AppSettings()
        expected.hasFinishedSetup = true
        expected.notifications.finished = true
        #expect(odd == expected)
    }

    @Test func survivesARoundTrip() throws {
        var settings = AppSettings()
        settings.menuBarStyle = .iconAndSpeed
        settings.normalLimits = SpeedLimits(download: 5000, upload: 0)
        settings.slowMode.usesSchedule = true
        settings.slowMode.schedule.end = 60
        settings.ownEngine = .init(address: "https://nas.local:8384", apiKey: "k")
        #expect(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)) == settings)
    }

    @Test(arguments: [
        ("127.0.0.1:8384", "http://127.0.0.1:8384"), (" https://nas.local:8384 ", "https://nas.local:8384"), ("ftp://nas", nil), ("", nil), ("http://", nil),
    ] as [(String, String?)])
    func understandsAddresses(_ typed: String, _ url: String?) {
        #expect(AppSettings.OwnEngine(address: typed, apiKey: " k\n").endpoint?.url.absoluteString == url)
        #expect(AppSettings.OwnEngine(address: "x:1", apiKey: " k\n").endpoint?.apiKey == "k")
    }
}
