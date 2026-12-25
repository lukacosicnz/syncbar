import AppKit

/// The menu bar shown while one of the app's windows is in front. Also what makes the standard shortcuts work.
enum MainMenu {
    static func make(target: AnyObject, settings: Selector, about: Selector) -> NSMenu {
        let main = NSMenu()
        main.add("SyncBar", [
            item("About SyncBar", about, target: target),
            .separator(),
            item("Settings…", settings, ",", target: target),
            .separator(),
            item("Hide SyncBar", #selector(NSApplication.hide), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications)),
            .separator(),
            item("Quit SyncBar", #selector(NSApplication.terminate), "q"),
        ])
        main.add("File", [item("Close Window", #selector(NSWindow.performClose), "w")])
        main.add("Edit", editing)
        main.add("View", [item("Enter Full Screen", #selector(NSWindow.toggleFullScreen), "f", [.command, .control])])
        NSApp.windowsMenu = main.add("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize), "m"),
            item("Zoom", #selector(NSWindow.performZoom)),
            .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront)),
        ])
        return main
    }

    /// Just enough for a password field: pasting is how most passwords get there.
    static func forTextEntry() -> NSMenu {
        let main = NSMenu()
        main.add("SyncBar", [item("Quit", #selector(NSApplication.terminate), "q")])
        main.add("Edit", editing)
        return main
    }

    private static var editing: [NSMenuItem] {
        [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste), "v"),
            item("Delete", #selector(NSText.delete)),
            item("Select All", #selector(NSText.selectAll), "a"),
        ]
    }

    private static func item(_ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        return item
    }
}

private extension NSMenu {
    @discardableResult
    func add(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
        let menu = NSMenu(title: title)
        for item in items { menu.addItem(item) }
        let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        holder.submenu = menu
        addItem(holder)
        return menu
    }
}
