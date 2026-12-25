import AppKit

/// How each kind of window is dressed. The app shell and the stage share it, so screenshots match reality.
enum WindowStyle {
    enum Kind { case settings, activity, setup, accessHelp }

    static func apply(to window: NSWindow, for kind: Kind) {
        window.isReleasedWhenClosed = false
        switch kind {
        case .settings:
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            // For a moment only: the title is that of the pane it shows.
            window.title = "SyncBar Settings"
            window.toolbarStyle = .unified
            window.setContentSize(CGSize(width: 800, height: 600))
            window.contentMinSize = CGSize(width: 720, height: 480)
        case .activity:
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.title = "Activity"
            window.toolbarStyle = .unified
            window.setContentSize(CGSize(width: 780, height: 520))
            window.contentMinSize = CGSize(width: 600, height: 360)
        case .setup:
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.title = "Set Up SyncBar"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.setContentSize(CGSize(width: 640, height: 560))
        case .accessHelp:
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.title = "Folder Access"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
        }
    }
}
