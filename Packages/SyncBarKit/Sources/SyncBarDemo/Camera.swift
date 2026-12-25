import AppKit
import ScreenCaptureKit
import SwiftUI
@testable import SyncBarUI
import SyncCore

/// Opens the app's views in windows of their own, behind everything else, and takes pictures of them.
enum Camera {
    /// `serverSetup` is the assistant while it's setting up a server.
    enum Surface { case panel, settings(SettingsPane), activity(ActivityTab), setup(SetupStep), serverSetup, access, marks }

    /// The name of the row in the panel that has the pointer on it.
    static var hoveredRow: String?

    static var screen: NSScreen { NSScreen.screens[0] }
    private static let level = NSWindow.Level(Int(CGWindowLevelForKey(.desktopIconWindow)) + 2)

    static func open(_ surface: Surface, _ model: AppModel, dark: Bool, size: CGSize? = nil) -> NSWindow {
        let root: AnyView = switch surface {
        case .panel: AnyView(PanelView().padding(PanelController.margin).environment(\.hoveredRow, hoveredRow))
        case .settings(let pane): AnyView(SettingsView(pane: pane))
        case .activity(let tab): AnyView(ActivityView(tab: tab))
        case .setup(let step): AnyView(SetupView(step: step))
        case .serverSetup:
            AnyView(SetupView(step: .server) { flow in
                flow.pairing.destination = "me@homeserver"
                flow.pairing.setUp()
            })
        case .access: AnyView(AccessHelpView())
        case .marks: AnyView(MarksSheet().padding(PanelController.margin))
        }
        let window = make(root.environment(model).environment(WindowRouter()).environment(\.appearsActive, true), dark: dark)
        let style: SyncBarUI.WindowStyle.Kind? = switch surface {
        case .panel, .marks: nil
        case .settings: .settings
        case .activity: .activity
        case .setup, .serverSetup: .setup
        case .access: .accessHelp
        }
        if let style {
            SyncBarUI.WindowStyle.apply(to: window, for: style)
            if let size { window.setContentSize(size) }
        } else {
            window.styleMask = [.borderless, .fullSizeContentView]
            window.isOpaque = false
            window.hasShadow = false
            window.backgroundColor = .clear
        }
        return window
    }

    static func openBackdrop(_ view: some View, _ frame: CGRect, dark: Bool) -> NSWindow {
        let window = make(view, dark: dark)
        window.styleMask = [.borderless]
        window.level = NSWindow.Level(level.rawValue - 1)
        window.setFrame(frame, display: true)
        return window
    }

    private static func make(_ view: some View, dark: Bool) -> NSWindow {
        let window = StageWindow(contentViewController: NSHostingController(rootView: view))
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.level = level
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.animationBehavior = .none
        return window
    }

    /// Shows the windows, the backmost first, with their top left corners where they belong.
    static func show(_ windows: [(window: NSWindow, corner: CGPoint)]) async throws {
        for (window, corner) in windows {
            window.setFrameTopLeftPoint(corner)
            window.orderFrontRegardless()
        }
        // Long enough for data loaded in .task and entrance animations to settle. The panel sizes itself to its
        // content, growing upwards, so it is put back in place once that has happened.
        try await Task.sleep(for: .milliseconds(500))
        for (window, corner) in windows { window.setFrameTopLeftPoint(corner) }
        try await Task.sleep(for: .milliseconds(400))
    }

    /// One window by itself, without its shadow.
    static func photograph(_ window: NSWindow, to file: URL) async throws {
        let content = try await SCShareableContent.currentProcess
        guard let own = content.windows.first(where: { Int($0.windowID) == window.windowNumber }) else { throw CocoaError(.featureUnsupported) }
        let configuration = SCStreamConfiguration()
        configuration.ignoreShadowsSingleWindow = true
        try await take(SCContentFilter(desktopIndependentWindow: own), configuration, size: window.frame.size, to: file)
    }

    /// Several windows together, the way they lie on top of each other. Nothing else on the screen gets into the picture.
    static func photograph(_ windows: [NSWindow], in area: CGRect, to file: URL) async throws {
        let content = try await SCShareableContent.currentProcess
        let ids = Set(windows.map(\.windowNumber)), found = content.windows.filter { ids.contains(Int($0.windowID)) }
        guard found.count == ids.count, let display = content.displays.first(where: { $0.displayID == screen.displayID }) else { throw CocoaError(.featureUnsupported) }
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = CGRect(x: area.minX - screen.frame.minX, y: screen.frame.maxY - area.maxY, width: area.width, height: area.height)
        try await take(SCContentFilter(display: display, including: found), configuration, size: area.size, to: file)
    }

    private static func take(_ filter: SCContentFilter, _ configuration: SCStreamConfiguration, size: CGSize, to file: URL) async throws {
        configuration.showsCursor = false
        configuration.width = Int(size.width * screen.backingScaleFactor)
        configuration.height = Int(size.height * screen.backingScaleFactor)
        let bitmap = NSBitmapImageRep(cgImage: try await capture(filter, configuration))
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: file)
    }
}

/// The system answers one capture at a time and silently drops requests that overlap, for example when two
/// copies of this tool run at once. Without a limit that would hang forever.
private func capture(_ filter: SCContentFilter, _ configuration: SCStreamConfiguration) async throws -> CGImage {
    try await withCheckedThrowingContinuation { continuation in
        let once = Once()
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, error in
            let result: Result<CGImage, any Error> = image.map { .success($0) } ?? .failure(error ?? CocoaError(.featureUnsupported))
            once.run { continuation.resume(with: result) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { once.run { continuation.resume(throwing: CocoaError(.userCancelled)) } }
    }
}

private nonisolated final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var isDone = false
    func run(_ action: () -> Void) {
        let isFirst = lock.withLock { defer { isDone = true }; return !isDone }
        if isFirst { action() }
    }
}

/// Draws its controls as if it were the active window, without taking focus from anyone.
final class StageWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    // Not public: AppKit asks these when it decides between active and inactive colors.
    @objc(_hasActiveAppearance) func pretendActiveAppearance() -> Bool { true }
    @objc(_hasActiveAppearanceIgnoringKeyFocus) func pretendActiveAppearanceIgnoringKeyFocus() -> Bool { true }
    @objc(hasKeyAppearance) func pretendKeyAppearance() -> Bool { true }
    @objc(_hasKeyAppearance) func pretendPrivateKeyAppearance() -> Bool { true }
    @objc(hasMainAppearance) func pretendMainAppearance() -> Bool { true }
    @objc(_hasMainAppearance) func pretendPrivateMainAppearance() -> Bool { true }
    @objc(_hasActiveControls) func pretendActiveControls() -> Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

extension NSScreen {
    var displayID: CGDirectDisplayID { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? CGMainDisplayID() }
}
