import AppKit
import SwiftUI
@testable import SyncBarUI
import SyncCore

/// Renders real windows with demo data and photographs them. Used while designing and to produce the pictures in
/// the README.
///
///     SyncBarDemo shoot --out shots --only panel/syncing,settings/folders --appearance dark
///     SyncBarDemo shoot --out shots --only settings/folders@problems,scene/desktop
///     SyncBarDemo shoot --out shots --only activity/remaining --size 780x520 --wallpaper 1040
///     SyncBarDemo shoot --out shots --only panel/mesh --hover homeserver
///     SyncBarDemo list
///
/// Windows open behind everything else and never take focus. A window is photographed by itself, unless `--wallpaper`
/// says how wide the picture should be: then it lies in the middle of one.
enum Stage {
    struct Shot {
        var name: String
        var scenario: DemoScenario
        var subject: Subject
        enum Subject { case one(Camera.Surface), desktop, states }
        var fileName: String { name.replacing("/", with: "-").replacing("@", with: "-") }
    }

    static let catalogue: [String] =
        ["marks", "access", "scene/desktop", "scene/states", "scene/setup"] + DemoScenario.allCases.map { "panel/\($0.rawValue)" } + SettingsPane.allCases.map { "settings/\($0.rawValue)" }
        + ActivityTab.allCases.map { "activity/\($0.rawValue)" } + SetupStep.allCases.map { "setup/\($0.rawValue)" }

    /// Handles the command line and exits.
    static func main(_ arguments: [String]) -> Never {
        func option(_ name: String) -> String? { Self.option(name, in: arguments) }
        guard arguments.first == "shoot" else {
            print(catalogue.joined(separator: "\n"))
            exit(0)
        }
        let names = option("only")?.split(separator: ",").map(String.init) ?? catalogue
        let appearances = (option("appearance") ?? "dark,light").split(separator: ",").map(String.init)
        let output = URL(filePath: option("out") ?? "shots", directoryHint: .isDirectory)
        let isPage = option("backdrop") == "page"
        let wallpaper = option("wallpaper").flatMap { Double($0) }.map { CGFloat($0) }
        Camera.hoveredRow = option("hover")
        let size = option("size").map { $0.split(separator: "x").compactMap { Double($0) } }.flatMap { $0.count == 2 ? CGSize(width: $0[0], height: $0[1]) : nil }

        NSApplication.shared.setActivationPolicy(.accessory)
        Task { @MainActor in
            var failed = false
            try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            for name in names {
                guard let shot = parse(name) else {
                    print("unknown shot: \(name)")
                    failed = true
                    continue
                }
                for appearance in appearances {
                    let file = output.appending(path: "\(shot.fileName)-\(appearance).png"), dark = appearance == "dark"
                    do {
                        switch shot.subject {
                        case .one(let surface): try await shoot(surface, shot.scenario, dark: dark, size: size, isPage: isPage, wallpaper: wallpaper, to: file)
                        case .desktop: try await shootDesktop(dark: dark, to: file)
                        case .states: try await shootStates(dark: dark, to: file)
                        }
                        print(file.path(percentEncoded: false))
                    } catch {
                        print("\(name): \(error.localizedDescription)")
                        failed = true
                    }
                }
            }
            exit(failed ? 1 : 0)
        }
        NSApplication.shared.run()
        exit(0)
    }

    static func option(_ name: String, in arguments: [String]) -> String? {
        arguments.firstIndex(of: "--" + name).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    }

    static func parse(_ name: String) -> Shot? {
        let parts = name.split(separator: "@").map(String.init)
        let path = parts[0].split(separator: "/").map(String.init)
        let scenario = parts.count > 1 ? DemoScenario(rawValue: parts[1]) : nil
        if parts.count > 1, scenario == nil { return nil }
        func shot(_ surface: Camera.Surface, _ fitting: DemoScenario) -> Shot { Shot(name: name, scenario: scenario ?? fitting, subject: .one(surface)) }
        switch (path[0], path.count > 1 ? path[1] : "") {
        case ("marks", _): return shot(.marks, .upToDate)
        case ("access", _): return shot(.access, .problems)
        case ("scene", "desktop"): return Shot(name: name, scenario: .syncing, subject: .desktop)
        case ("scene", "states"): return Shot(name: name, scenario: .upToDate, subject: .states)
        case ("scene", "setup"): return shot(.serverSetup, .noServer)
        case ("panel", let state): return DemoScenario(rawValue: state).map { shot(.panel, $0) }
        case ("settings", let pane): return SettingsPane(rawValue: pane).map { shot(.settings($0), .upToDate) }
        case ("activity", let tab): return ActivityTab(rawValue: tab).map { shot(.activity($0), $0 == .remaining ? .syncing : $0 == .failed ? .problems : .upToDate) }
        case ("setup", let step):
            return SetupStep(rawValue: step).map { step in
                let fitting: DemoScenario = switch step {
                case .welcome, .engine: .notInstalled
                case .server: .noServer
                case .folder: .noFolders
                case .done: .syncing
                }
                return shot(.setup(step), fitting)
            }
        default: return nil
        }
    }

    private static func model(_ scenario: DemoScenario, _ settings: AppSettings = AppSettings()) -> AppModel {
        AppModel(service: DemoService(scenario), snapshot: scenario.snapshot(), settings: settings, defaults: nil)
    }

    /// Between a window and the edge of the picture.
    private static let gap: CGFloat = 44

    private static func shoot(_ surface: Camera.Surface, _ scenario: DemoScenario, dark: Bool, size: CGSize?, isPage: Bool, wallpaper: CGFloat?, to file: URL) async throws {
        let window = Camera.open(surface, model(scenario), dark: dark, size: size)
        let visible = Camera.screen.visibleFrame, side = wallpaper.map { max(gap, ($0 - window.frame.width) / 2) } ?? 0
        let corner = CGPoint(x: visible.minX + 40 + max(side, 40), y: visible.maxY - 60)
        defer { window.orderOut(nil) }
        switch surface {
        case .panel, .marks:
            let area = CGRect(x: visible.minX + 40, y: visible.minY, width: 640, height: visible.height)
            let backdrop = Camera.openBackdrop(Backdrop(dark: dark, isPage: isPage), area, dark: dark)
            defer { backdrop.orderOut(nil) }
            try await Camera.show([(backdrop, CGPoint(x: area.minX, y: area.maxY)), (window, corner)])
            try await Camera.photograph([backdrop, window], in: window.frame.intersection(area), to: file)
        case .settings, .activity, .setup, .serverSetup, .access:
            let area = CGRect(x: corner.x, y: corner.y - window.frame.height, width: window.frame.width, height: window.frame.height).insetBy(dx: -side, dy: -gap)
            let backdrop = wallpaper.map { _ in Camera.openBackdrop(Backdrop(dark: dark).overlay { WindowShadow(size: window.frame.size) }, area, dark: dark) }
            defer { backdrop?.orderOut(nil) }
            try await Camera.show((backdrop.map { [($0, CGPoint(x: area.minX, y: area.maxY))] } ?? []) + [(window, corner)])
            // Somewhere in the middle.
            if case .serverSetup = surface { try await Task.sleep(for: .seconds(3.2)) }
            if let backdrop {
                try await Camera.photograph([backdrop, window], in: area, to: file)
            } else {
                try await Camera.photograph(window, to: file)
            }
        }
    }

    /// The app in use: its icon in the menu bar, the panel below, and the settings.
    private static func shootDesktop(dark: Bool, to file: URL) async throws {
        var settings = AppSettings()
        settings.menuBarStyle = .iconAndSpeed
        let model = model(.syncing, settings)
        let visible = Camera.screen.visibleFrame, area = CGRect(x: visible.minX + 40, y: visible.maxY - 840, width: 1400, height: 830)
        let window = Camera.open(.settings(.speed), model, dark: dark, size: CGSize(width: 820, height: 620))
        let desktop = Desktop(model: model, dark: dark).overlay(alignment: .topLeading) { WindowShadow(size: window.frame.size).offset(x: 100, y: 110) }
        let backdrop = Camera.openBackdrop(desktop, area, dark: dark)
        let panel = Camera.open(.panel, model, dark: dark)
        let windows = [backdrop, window, panel]
        defer { windows.forEach { $0.orderOut(nil) } }
        let margin = PanelController.margin
        try await Camera.show([(backdrop, CGPoint(x: area.minX, y: area.maxY)), (window, CGPoint(x: area.minX + 100, y: area.maxY - 110)),
                               (panel, CGPoint(x: area.maxX - 20 - Metrics.panelWidth - margin, y: area.maxY - Desktop.menuBarHeight - 5 + margin))])
        try await Camera.photograph(windows, in: area, to: file)
    }

    /// The panel in three different moods.
    private static func shootStates(dark: Bool, to file: URL) async throws {
        let states: [DemoScenario] = [.upToDate, .problems, .serverOffline]
        let margin = PanelController.margin
        let panels = states.map { Camera.open(.panel, model($0), dark: dark) }
        let visible = Camera.screen.visibleFrame, width = Metrics.panelWidth * CGFloat(states.count) + gap * CGFloat(states.count + 1)
        let frame = CGRect(x: visible.minX + 40, y: visible.minY, width: width, height: visible.height)
        let backdrop = Camera.openBackdrop(Backdrop(dark: dark), frame, dark: dark)
        defer { ([backdrop] + panels).forEach { $0.orderOut(nil) } }
        let corners = panels.indices.map { CGPoint(x: frame.minX + gap + CGFloat($0) * (Metrics.panelWidth + gap) - margin, y: frame.maxY - gap + margin) }
        try await Camera.show([(backdrop, CGPoint(x: frame.minX, y: frame.maxY))] + Array(zip(panels, corners)).map { ($0, $1) })
        // As tall as the tallest of them.
        let bottom = panels.map(\.frame.minY).min()! + margin - gap
        try await Camera.photograph([backdrop] + panels, in: CGRect(x: frame.minX, y: bottom, width: frame.width, height: frame.maxY - bottom).intersection(frame), to: file)
    }
}
