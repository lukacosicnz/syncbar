import AppKit
import SwiftUI
import SyncCore

/// The icon in the menu bar: shows the state, opens the panel, takes folders dropped on it.
final class StatusItemController: NSObject {
    private let model: AppModel
    private let router: WindowRouter
    private let panel: PanelController
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var shownIcon: Icon?
    private var shownToolTip: String?
    /// When the panel last opened or closed.
    private var changedAt = Date.distantPast
    private var clickedAt = Date.distantPast
    /// Keeps macOS from slowing the app down while there is something to watch.
    private var wakefulness: (any NSObjectProtocol)?

    private struct Icon: Equatable {
        var glyph: MenuBarIcon.Glyph
        var text: MenuBarIcon.Text?
    }

    init(model: AppModel, router: WindowRouter, panel: PanelController) {
        self.model = model
        self.router = router
        self.panel = panel
        super.init()

        item.autosaveName = "SyncBar"
        guard let button = item.button else { return }
        button.imagePosition = .imageOnly
        button.setAccessibilityLabel("SyncBar")
        // The system says when to open and close, which brings keyboard navigation along the menu bar.
        if #available(macOS 27, *) { item.expandedInterfaceDelegate = self }
        // Opens on mouse down, as menus do.
        button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        button.target = self
        button.action = #selector(pressed)
        acceptDrops(on: button)

        panel.onClose = { [weak self] in self?.panelDidClose() }
        follow { [weak self] in self?.refresh() }
    }

    // MARK: Opening

    /// Where the icon is. It can be out of sight: behind the notch, squeezed out by the menus of the active app, or
    /// switched off in System Settings.
    private var anchor: PanelController.Anchor? {
        // Every display has a menu bar with the icon in it. The mouse tells which one was clicked.
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.insetBy(dx: 0, dy: -1).contains(mouse) }), mouse.y >= screen.visibleFrame.maxY,
           let frame = item.button?.window?.frame, !(frame.minX...frame.maxX ~= mouse.x) || !screen.frame.intersects(frame), Date.now.timeIntervalSince(clickedAt) < 1 {
            return PanelController.Anchor(icon: CGRect(x: mouse.x - frame.width / 2, y: screen.visibleFrame.maxY, width: frame.width, height: screen.frame.maxY - screen.visibleFrame.maxY), screen: screen)
        }
        guard item.isVisible, let button = item.button, let window = button.window, window.occlusionState.contains(.visible) else { return nil }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }
        guard let screen else { return nil }
        // The camera housing covers this part of the menu bar.
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea, frame.midX > left.maxX, frame.midX < right.minX { return nil }
        return PanelController.Anchor(icon: frame, screen: screen)
    }

    func openPanel() {
        guard !panel.isOpen, let place = anchor ?? .corner(of: NSScreen.main) else { return }
        changedAt = .now
        panel.open(at: place)
        item.button?.highlight(true)
    }

    @objc private func pressed() {
        clickedAt = .now
        if let event = NSApp.currentEvent, event.type == .rightMouseDown || event.modifierFlags.contains(.control) { return showMenu() }
        // On macOS 27 the same click may already have arrived as the beginning or end of a session.
        guard Date.now.timeIntervalSince(changedAt) > 0.3 else { return }
        if panel.isOpen { panel.close() } else { openPanel() }
    }

    private func showMenu() {
        panel.close()
        guard let button = item.button else { return }
        // Built on demand so SwiftUI doesn't keep a hidden menu graph updated on every snapshot tick.
        let menu = NSHostingMenu(rootView: MoreMenu(showsWindows: true).environment(model).environment(router))
        button.highlight(true)
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: button.bounds.maxY + 6), in: button)
        button.highlight(false)
    }

    private func panelDidClose() {
        changedAt = .now
        item.button?.highlight(false)
        if #available(macOS 27, *) { item.expandedInterfaceSession?.cancel() }
    }

    // MARK: Appearance

    private func refresh() {
        let snapshot = model.snapshot, settings = model.settings
        stayAwake(snapshot.status == .syncing)
        guard let button = item.button else { return }
        let icon = Icon(glyph: MenuBarIcon.glyph(for: snapshot), text: MenuBarIcon.text(for: snapshot, settings))
        if icon != shownIcon {
            shownIcon = icon
            button.image = MenuBarIcon.image(icon.glyph, text: icon.text)
        }
        let toolTip = "\(snapshot.headline)\n\(snapshot.detail())"
        if toolTip != shownToolTip {
            shownToolTip = toolTip
            button.toolTip = toolTip
            button.setAccessibilityValue(toolTip.replacing("\n", with: ", "))
        }
    }

    private func stayAwake(_ isBusy: Bool) {
        guard isBusy != (wakefulness != nil) else { return }
        wakefulness.map(ProcessInfo.processInfo.endActivity)
        wakefulness = isBusy ? ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Showing sync progress") : nil
    }

    // MARK: Dropping a folder

    private func acceptDrops(on button: NSStatusBarButton) {
        let target = DropTarget(frame: button.bounds)
        target.autoresizingMask = [.width, .height]
        target.onDrop = { [weak self] url in self?.router.openSettings(.folders, .addFolder(path: url.path(percentEncoded: false))) }
        target.canDrop = { [weak self] in self?.model.snapshot.engine.isRunning == true }
        button.addSubview(target)
    }
}

@available(macOS 27, *)
extension StatusItemController: NSStatusItemExpandedInterfaceDelegate {
    func statusItem(_ statusItem: NSStatusItem, didBegin expandedInterfaceSession: NSStatusItemExpandedInterfaceSession) {
        clickedAt = .now
        // Control-click means the menu here too.
        if NSEvent.modifierFlags.contains(.control) {
            expandedInterfaceSession.cancel()
            // A menu keeps its caller waiting. This way that is only the run loop, not the main queue as well.
            return RunLoop.main.perform { MainActor.assumeIsolated { self.showMenu() } }
        }
        // A click on the icon first closes the panel, because it is a click outside of it. It shouldn't come back.
        guard Date.now.timeIntervalSince(changedAt) > 0.3 else { return expandedInterfaceSession.cancel() }
        openPanel()
    }

    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) { panel.close() }
}

/// Lies over the icon to catch folders, and lets everything else through.
private final class DropTarget: NSView {
    var onDrop: (URL) -> Void = { _ in }
    var canDrop: () -> Bool = { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { folder(in: sender) != nil && canDrop() ? .link : [] }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let folder = folder(in: sender) else { return false }
        // Let the drag end first; a window opening in the middle of it would get in its way.
        Task { onDrop(folder) }
        return true
    }

    private func folder(in info: any NSDraggingInfo) -> URL? {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.first(where: \.isFolder)
    }
}

/// Runs `action` now and again after every change to anything observable it has read.
func follow(_ action: @escaping @MainActor () -> Void) {
    withObservationTracking(action) {
        // Called just before the change, so look again right after it.
        Task { @MainActor in follow(action) }
    }
}
