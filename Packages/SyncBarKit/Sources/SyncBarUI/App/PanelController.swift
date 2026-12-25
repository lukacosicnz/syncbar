import AppKit
import SwiftUI
import SyncCore
import SyncthingKit

/// Shows the panel below the menu bar icon without taking the active app's place.
final class PanelController: NSObject, NSWindowDelegate {
    struct Anchor {
        /// Where the icon is, or a point at the edge of the menu bar when it can't be seen.
        var icon: CGRect
        var screen: NSScreen

        /// `nil` while the Mac has no display.
        static func corner(of screen: NSScreen?) -> Anchor? {
            guard let screen = screen ?? NSScreen.screens.first else { return nil }
            return Anchor(icon: CGRect(x: screen.frame.maxX - 60, y: screen.visibleFrame.maxY, width: 0, height: 0), screen: screen)
        }
    }

    /// Room around the panel for its shadow. The window is as tall as the screen allows and mostly empty, so the
    /// panel can grow and shrink smoothly without the window having to follow.
    static let margin: CGFloat = 30
    /// Between the menu bar and the panel. Part of the window as well, for the shadow.
    private static let gap: CGFloat = 5
    private static let fade = Duration.milliseconds(120)

    /// Whether the panel is in front of the app's other windows.
    static var isShowing: Bool { NSApp.windows.contains { $0 is PanelWindow && $0.isVisible } }

    var onClose: () -> Void = {}
    private(set) var isOpen = false
    private let model: AppModel
    private let router: WindowRouter
    private let audience: Audience
    private var window: PanelWindow?
    private var clickMonitor: Any?
    private var transition: Task<Void, Never>?
    private var presentation = PanelPresentation()

    init(model: AppModel, router: WindowRouter, audience: Audience) {
        self.model = model
        self.router = router
        self.audience = audience
        super.init()
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(close), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(close), name: NSWorkspace.screensDidSleepNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(close), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    func open(at anchor: Anchor) {
        guard !isOpen else { return }
        isOpen = true
        let area = anchor.screen.visibleFrame
        let top = min(anchor.icon.minY, area.maxY) - Self.gap
        let height = top - area.minY - 8
        presentation.maxHeight = height

        // Left edges line up, as with the system's own panels, unless that runs off the screen.
        let left = min(max(anchor.icon.minX - 8, area.minX + 8), area.maxX - Metrics.panelWidth - 8)
        presentation.isShown = true
        let window = window ?? makeWindow()
        self.window = window
        window.setFrame(CGRect(x: left - Self.margin, y: top - height, width: Metrics.panelWidth + Self.margin * 2, height: height + Self.gap), display: true)
        // A new window lays itself out first. Nobody should see its rows find their places.
        window.contentView?.layoutSubtreeIfNeeded()
        window.makeKeyAndOrderFront(nil)
        transition?.cancel()
        transition = Task { await Self.fade(window, to: 1) }
        // Clicks in other apps don't arrive here otherwise. Those in our own windows take the focus away instead.
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
        audience.set(.panel, isWatching: true)
    }

    @objc func close() {
        guard isOpen else { return }
        isOpen = false
        presentation.isShown = false
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        audience.set(.panel, isWatching: false)
        onClose()
        transition?.cancel()
        transition = Task { [weak self, window] in
            // Gone for good once it has faded, unless it was opened again in the meantime.
            if let window { await Self.fade(window, to: 0) }
            guard !Task.isCancelled, let self, !self.isOpen else { return }
            // Detach the hosting view and close the window so a closed panel stops observing snapshots, timers and CA animations.
            self.window?.contentView = nil
            self.window?.delegate = nil
            self.window?.close()
            self.window = nil
        }
    }

    /// Fades the window as a whole, as menus do. Glass that is made transparent by itself loses its blur on the way.
    ///
    /// Done by hand because `animator()` can't be relied on here: in a window that had been still for a while it counted
    /// from some earlier moment, and the panel was gone at once.
    private static func fade(_ window: NSWindow, to end: CGFloat) async {
        let step = Duration.milliseconds(8), start = window.alphaValue
        // The first frame of a new window takes a while. It shouldn't use up the time.
        try? await Task.sleep(for: step)
        let begin = ContinuousClock.now
        while !Task.isCancelled {
            let progress = min(1, (ContinuousClock.now - begin) / fade)
            window.alphaValue = start + (end - start) * progress * (2 - progress)
            guard progress < 1 else { return }
            try? await Task.sleep(for: step)
        }
    }

    private func makeWindow() -> PanelWindow {
        let root = PanelStage(presentation: presentation, margin: Self.margin, gap: Self.gap).environment(model).environment(router)
        let window = PanelWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: true)
        window.contentView = FirstClickHostingView(rootView: root)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .popUpMenu
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        window.animationBehavior = .none
        window.alphaValue = 0
        window.hidesOnDeactivate = false
        window.canHide = false
        window.isReleasedWhenClosed = false
        window.title = "SyncBar"
        window.onCancel = { [weak self] in self?.close() }
        window.delegate = self
        return window
    }

    /// Another window took over: one of ours was opened, or the user switched apps with the keyboard. A question
    /// attached to the panel itself also becomes key, and must not close what it belongs to.
    func windowDidResignKey(_ notification: Notification) {
        Task {
            guard isOpen, let window, window.attachedSheet == nil, window.childWindows?.contains(where: \.isVisible) != true else { return }
            if !window.isKeyWindow { close() }
        }
    }
}

/// What the panel's view needs to know about its window.
@Observable
final class PanelPresentation {
    var isShown = false
    var maxHeight: CGFloat = 700
    /// Last health readings shown in the panel, kept across teardown so reopening doesn't start blank.
    @ObservationIgnored var healthReports: [DeviceID: HealthReport] = [:]
}

private struct PanelStage: View {
    var presentation: PanelPresentation
    var margin: CGFloat
    var gap: CGFloat

    var body: some View {
        PanelView(maxHeight: presentation.maxHeight - margin)
            .environment(presentation)
            .padding(.horizontal, margin)
            .padding(.top, gap)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// Takes keyboard input without making the app active.
private final class PanelWindow: NSPanel {
    var onCancel: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onCancel() }
}

/// The first click counts, even though the panel isn't part of the active app.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
