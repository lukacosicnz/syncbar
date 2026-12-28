// swift-tools-version: 6.2
import PackageDescription

/// Layering (each module only knows the ones above it):
///
///   SyncthingKit   REST client, event stream and wire models. Foundation only.
///   EngineKit      Installs, verifies and supervises the Syncthing daemon through launchd.
///   ServerSetup    Sets up Syncthing on a remote Linux/macOS host over ssh.
///   SyncCore       Domain model, status resolution, ETA, policies and the live session.
///   SyncBarUI      SwiftUI / AppKit front end. The app target is only an entry point.
let base: [SwiftSetting] = [.swiftLanguageMode(.v6)]
let mainActor: [SwiftSetting] = base + [.defaultIsolation(MainActor.self)]

let package = Package(
    name: "SyncBarKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "SyncBarUI", targets: ["SyncBarUI"]),
        .library(name: "SyncCore", targets: ["SyncCore"]),
    ],
    targets: [
        .target(name: "SyncthingKit", swiftSettings: base),
        .target(name: "EngineKit", dependencies: ["SyncthingKit"], swiftSettings: base),
        .target(name: "ServerSetup", dependencies: ["SyncthingKit"], swiftSettings: base),
        .target(name: "SyncCore", dependencies: ["SyncthingKit", "EngineKit", "ServerSetup"],
                resources: [.copy("Session/GitHandoff.py"), .copy("Session/GitDiscovery.py")], swiftSettings: base),
        .target(name: "SyncBarUI", dependencies: ["SyncCore", "ServerSetup", "EngineKit", "SyncthingKit"], swiftSettings: mainActor),
        // Photographs every screen with demo data, and drives the real app for tests. Not shipped.
        .executableTarget(name: "SyncBarDemo", dependencies: ["SyncBarUI"], swiftSettings: mainActor),

        .testTarget(name: "SyncthingKitTests", dependencies: ["SyncthingKit"], swiftSettings: base),
        .testTarget(name: "EngineKitTests", dependencies: ["EngineKit", "SyncthingKit"], swiftSettings: base),
        .testTarget(name: "ServerSetupTests", dependencies: ["ServerSetup", "SyncthingKit"], swiftSettings: base),
        .testTarget(name: "SyncCoreTests", dependencies: ["SyncCore", "SyncthingKit"], swiftSettings: base),
        .testTarget(name: "IntegrationTests", dependencies: ["SyncCore", "EngineKit", "ServerSetup", "SyncthingKit"], swiftSettings: base),
    ]
)
