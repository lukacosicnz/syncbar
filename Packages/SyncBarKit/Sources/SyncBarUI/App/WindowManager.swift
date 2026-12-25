import AppKit
import SwiftUI
import SyncCore

/// Opens the app's ordinary windows, one of each kind.
///
/// While any of them is open the app is a regular one, with a menu bar and a place in the Dock and the app
/// switcher, so that a window can be found again. With the last window it goes back to being just an icon.
final class WindowManager: NSObject, NSWindowDelegate {
    fileprivate enum Kind: String { case settings, activity, setup, accessHelp }

    private let model: AppModel
    private let router: WindowRouter
    private let audience: Audience
    private let navigator = SettingsNavigator()
    private let activity = WindowRequest(ActivityTab.recent)
    private let setup = WindowRequest(SetupStep.welcome)
    private var windows: [Kind: NSWindow] = [:]

    init(model: AppModel, router: WindowRouter, audience: Audience) {
        self.model = model
        self.router = router
        self.audience = audience
        super.init()
        router.openSettings = { [weak self] in self?.openSettings($0, $1) }
        router.openActivity = { [weak self] in self?.openActivity($0) }
        router.openSetup = { [weak self] in self?.openSetup($0) }
        router.closeSetup = { [weak self] in self?.windows[.setup]?.close() }
        router.openAccessHelp = { [weak self] in self?.openAccessHelp() }
    }

    var hasOpenWindow: Bool { !windows.isEmpty }
    /// Someone can see what is going on without a notification.
    var isInFront: Bool { NSApp.isActive && windows.values.contains { $0.isVisible && !$0.isMiniaturized } }

    private func openSettings(_ pane: SettingsPane, _ focus: SettingsFocus?) {
        // Coming back without a wish leads to where one left off.
        if windows[.settings] == nil || pane != .general || focus != nil { navigator.open(pane, focus: focus) }
        show(.settings) { SettingsView(navigator: navigator) }
    }

    private func openActivity(_ tab: ActivityTab) {
        activity.open(tab)
        show(.activity) { ActivityRoot(request: activity) }
    }

    private func openSetup(_ step: SetupStep) {
        setup.open(step)
        show(.setup) { SetupRoot(request: setup) }
    }
    private func openAccessHelp() { show(.accessHelp) { AccessHelpView() } }

    private func show(_ kind: Kind, _ content: () -> some View) {
        router.closePanel()
        let window = windows[kind] ?? make(kind, content().environment(model).environment(router))
        windows[kind] = window
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        // Visible even if macOS decides that this isn't the moment for another app to become active.
        window.orderFrontRegardless()
        NSApp.activate()
        Task {
            // Becoming a regular app takes a moment, and activating may not work before that.
            try? await Task.sleep(for: .milliseconds(100))
            if !NSApp.isActive, window.isVisible { NSApp.activate() }
        }
    }

    private func make(_ kind: Kind, _ content: some View) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        WindowStyle.apply(to: window, for: kind.style)
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.center()
        // Settings and activity come back where they were. The assistants are fine in the middle.
        if kind == .settings || kind == .activity { window.setFrameAutosaveName("SyncBar.\(kind.rawValue)") }
        window.delegate = self
        return window
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, let kind = windows.first(where: { $0.value === window })?.key else { return }
        windows[kind] = nil
        if kind == .settings { navigator.sheet = nil }
        updateAudience()
        // Views stop their work when they disappear, which closing alone doesn't make them do.
        Task {
            window.contentViewController = nil
            guard windows.isEmpty else { return }
            NSApp.setActivationPolicy(.accessory)
            // Gives the focus back to whatever was in front before.
            NSApp.hide(nil)
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) { updateAudience() }
    private func updateAudience() { audience.set(.windows, isWatching: windows.values.contains { $0.occlusionState.contains(.visible) }) }
}

private extension WindowManager.Kind {
    var style: WindowStyle.Kind {
        switch self {
        case .settings: .settings
        case .activity: .activity
        case .setup: .setup
        case .accessHelp: .accessHelp
        }
    }
}

/// What a window was asked to show. Counts requests, so asking for the same thing twice works.
@Observable
final class WindowRequest<Subject> {
    private(set) var subject: Subject
    private(set) var count = 0

    init(_ subject: Subject) { self.subject = subject }

    func open(_ subject: Subject) {
        self.subject = subject
        count += 1
    }
}

private struct ActivityRoot: View {
    var request: WindowRequest<ActivityTab>
    var body: some View { ActivityView(tab: request.subject, request: request.count) }
}

private struct SetupRoot: View {
    var request: WindowRequest<SetupStep>
    var body: some View { SetupView(step: request.subject, request: request.count) }
}
