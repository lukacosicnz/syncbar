import EngineKit
import Foundation
import SyncCore

/// How the app was started. Without arguments, as nearly always, everything has its default.
struct LaunchOptions {
    /// `--demo syncing`: pretend data, touches nothing.
    var demo: DemoScenario?
    /// `--profile test`: a Syncthing, settings and launch agent of its own, next to the normal one. For trying
    /// things out without risking the real setup.
    var profile: String?

    static let bundleID = Bundle.main.bundleIdentifier ?? "com.lukacosic.syncbar"

    init(_ arguments: [String]) {
        func value(of name: String) -> String? {
            arguments.firstIndex(of: "--" + name).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        }
        demo = value(of: "demo").flatMap(DemoScenario.init)
        profile = value(of: "profile").flatMap { name in !name.isEmpty && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } ? name : nil }
    }

    /// What to say instead of starting when the arguments make no sense. A typo in `--demo` mustn't start the real app.
    static func help(for arguments: [String]) -> String? {
        let options = LaunchOptions(arguments)
        let isFine = !arguments.contains("--help") && (options.demo != nil || !arguments.contains("--demo")) && (options.profile != nil || !arguments.contains("--profile"))
        return isFine ? nil : """
            SyncBar                      the app itself
            SyncBar --demo <scenario>    pretend data, touches nothing. One of: \(DemoScenario.allCases.map(\.rawValue).joined(separator: ", "))
            SyncBar --profile <name>     a Syncthing, settings and launch agent of its own. Letters and digits only
            """
    }

    /// Only the normal app is limited to one copy at a time.
    var isOrdinary: Bool { demo == nil && profile == nil }

    var support: URL {
        let folder = URL.applicationSupportDirectory.appending(path: "SyncBar", directoryHint: .isDirectory)
        return profile.map { folder.appending(path: "Profiles/\($0)", directoryHint: .isDirectory) } ?? folder
    }

    /// `nil` for a demo, which remembers nothing.
    var defaults: UserDefaults? {
        if demo != nil { return nil }
        return profile.map { UserDefaults(suiteName: "\(Self.bundleID).\($0)") ?? .standard } ?? .standard
    }

    var enginePaths: EnginePaths {
        guard let profile else { return .standard(label: Self.bundleID + ".syncthing") }
        let label = "\(Self.bundleID).\(profile).syncthing"
        return EnginePaths(label: label, home: support.appending(path: "Syncthing", directoryHint: .isDirectory), binary: support.appending(path: "Engine/syncthing"),
                           agentPlist: URL.libraryDirectory.appending(path: "LaunchAgents/\(label).plist"), log: support.appending(path: "syncthing.log"))
    }
}
