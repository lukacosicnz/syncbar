import AppKit
import SyncCore

/// The app itself. The target in the Xcode project only calls this.
public enum SyncBarMain {
    public static func run() -> Never {
        if AskPass.isRequested { AskPass.run() }
        if let help = LaunchOptions.help(for: CommandLine.arguments) {
            print(help)
            exit(64)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate(LaunchOptions(CommandLine.arguments))
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
        exit(0)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let options: LaunchOptions
    private let model: AppModel
    private let router = WindowRouter()
    private let panel: PanelController
    private let windows: WindowManager
    private var statusItem: StatusItemController?
    private var notifier: Notifier?

    init(_ options: LaunchOptions) {
        self.options = options
        let service: any SyncService = if let scenario = options.demo {
            DemoService(scenario, animated: true)
        } else {
            SyncSession(host: LaunchdHost(paths: options.enginePaths), provisioner: SSHProvisioner(askPassHelper: Bundle.main.executableURL),
                        memoryFile: options.support.appending(path: "session.json"))
        }
        model = AppModel(service: service, defaults: options.defaults)
        let audience = Audience(service: service)
        panel = PanelController(model: model, router: router, audience: audience)
        windows = WindowManager(model: model, router: router, audience: audience)
        super.init()
        router.closePanel = { [panel] in panel.close() }
        router.quit = { NSApp.terminate(nil) }
    }

    // MARK: Starting

    func applicationDidFinishLaunching(_ notification: Notification) {
        if options.isOrdinary, handOverToRunningCopy() { return }
        NSApp.mainMenu = MainMenu.make(target: self, settings: #selector(openSettings), about: #selector(openAbout))
        let statusItem = StatusItemController(model: model, router: router, panel: panel)
        self.statusItem = statusItem
        model.start()
        if let defaults = options.defaults, Bundle.main.bundleIdentifier != nil {
            notifier = Notifier(model: model, defaults: defaults, isWatching: { [panel, windows] in panel.isOpen || windows.isInFront }, open: { [weak self] in self?.open($0, folderID: $1) })
        }
        if options.demo == nil { Task { await welcome() } }
    }

    /// Two copies would both pause, resume and notify. The one that is there already wins.
    private func handOverToRunningCopy() -> Bool {
        guard let id = Bundle.main.bundleIdentifier, let other = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: { $0 != .current && !$0.isTerminated }),
              let url = other.bundleURL else { return false }
        // Opening it again makes it show itself.
        NSWorkspace.shared.openApplication(at: url, configuration: .init()) { _, _ in exit(0) }
        return true
    }

    /// The first time, there is something to set up, or at least to show.
    private func welcome() async {
        guard !model.settings.hasFinishedSetup else { return }
        // While Syncthing is starting, nobody knows yet whether it has a server and folders.
        while [.checking, .starting].contains(model.snapshot.status) { try? await Task.sleep(for: .milliseconds(200)) }
        if case .setUp = model.snapshot.status { return router.openSetup(.welcome) }
        // Someone who already uses Syncthing has nothing to set up. Show them where everything is.
        model.settings.hasFinishedSetup = true
        statusItem?.openPanel()
    }

    // MARK: Opening

    /// The app was opened while it is running, which is also what people do who can't find its icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if hasVisibleWindows, windows.hasOpenWindow { return true }
        if case .setUp(.engine) = model.snapshot.status { router.openSetup(.welcome) } else { statusItem?.openPanel() }
        return false
    }

    private func open(_ destination: Announcement.Destination, folderID: String?) {
        switch destination {
        case .panel: statusItem?.openPanel()
        case .failedItems: router.openActivity(.failed)
        case .conflicts: router.openActivity(.conflicts)
        case .gitHandoff:
            if let folderID {
                router.openSettings(.folders, .gitHandoff(folderID: folderID))
            } else {
                router.openSettings(.folders)
            }
        }
    }

    @objc private func openSettings() { router.openSettings(.general) }
    @objc private func openAbout() { router.openSettings(.about) }

    // MARK: Quitting

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Never made it past the check for another copy.
        guard statusItem != nil else { return .terminateNow }
        var resumesFirst = false
        if let pause = model.snapshot.pause, pause.reason == .user, let end = pause.until, !isSystemEnding {
            switch askAboutPause(until: end) {
            case .alertFirstButtonReturn: resumesFirst = true
            case .alertSecondButtonReturn: break
            default: return .terminateCancel
            }
        }
        let service = model.service
        let farewell = Task {
            if resumesFirst { try? await service.resume() }
            await service.prepareToQuit()
        }
        // Quitting must not hang on a daemon that doesn't answer. A task group would: it waits for all of its tasks.
        let limit = Task {
            try? await Task.sleep(for: .seconds(4))
            farewell.cancel()
            sender.reply(toApplicationShouldTerminate: true)
        }
        Task {
            await farewell.value
            // Nothing left to wait for.
            limit.cancel()
        }
        return .terminateLater
    }

    /// Syncthing doesn't know when a pause should end. That is this app's job, which it can't do when it's closed.
    private func askAboutPause(until end: Date) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = "Syncing is paused until \(Format.clock(end).replacing("at ", with: ""))"
        alert.informativeText = "While SyncBar is closed, nothing resumes it."
        alert.addButton(withTitle: "Resume and Quit")
        alert.addButton(withTitle: "Quit and Stay Paused")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        return alert.runModal()
    }

    /// Whether the user logs out, restarts or shuts down. Nobody should have to answer questions then.
    private var isSystemEnding: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent, let reason = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) else { return false }
        return [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown].contains(OSType(reason.typeCodeValue))
            || [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown].contains(OSType(reason.enumCodeValue))
    }
}
