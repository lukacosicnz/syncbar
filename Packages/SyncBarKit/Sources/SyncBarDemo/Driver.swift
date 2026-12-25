import AppKit
import ApplicationServices
import ServiceManagement
import SyncBarUI

/// Runs the real app and works through a list of steps read from standard input: `SyncBarDemo drive --demo syncing`.
///
/// It presses things the way assistive software does, or sends clicks and keys to its own windows. An app may do that
/// to itself without any permission. So this also shows whether everything can be reached with VoiceOver.
///
///     press Settings          click Pause          menu Documents       key esc
///     wait 0.5                shot name            tree                 state
///     type some text          close Activity       rightclick SyncBar   set Server=example.com
///     raise Activity
///     pick /Users/me/Folder   select Folders       status 20            height 1100
///     disclose              drop Drag a folder here=/Users/me/Folder
///     enter Name=Work (like set, but without pressing Return)
///
/// With `--quiet` its windows stay behind all others and the panel doesn't take the keyboard, for working on
/// something else meanwhile.
@MainActor
enum Driver {
    static func main(_ arguments: [String]) -> Never {
        let output = arguments.firstIndex(of: "--out").map { arguments[$0 + 1] } ?? ProcessInfo.processInfo.environment["SYNCBAR_DRIVE"] ?? "."
        try? FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
        let steps = AsyncStream<String> { stream in
            Thread.detachNewThread {
                while let line = readLine() { stream.yield(line) }
                stream.finish()
            }
        }
        stopAtExceptions()
        leaveLoginItemsAlone()
        if arguments.contains("--quiet") { stayBehind() }
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            for await step in steps {
                let words = step.split(separator: " ", maxSplits: 1).map(String.init)
                guard let command = words.first, !command.hasPrefix("#") else { continue }
                await perform(command, words.count > 1 ? words[1] : "", output: output)
            }
            exit(0)
        }
        SyncBarMain.run()
    }

    /// AppKit would log an exception and go on. But one that passes through a Swift task leaves it in ruins, and what
    /// crashes later is something innocent.
    private static func stopAtExceptions() {
        let selector = #selector(NSApplication.reportException(_:))
        guard let method = class_getInstanceMethod(NSApplication.self, selector) else { return }
        let stop: @convention(block) (NSApplication, NSException) -> Void = { _, exception in
            say("✗ \(exception.name.rawValue): \(exception.reason ?? "")\n" + exception.callStackSymbols.prefix(24).joined(separator: "\n"))
            exit(1)
        }
        class_replaceMethod(NSApplication.self, selector, imp_implementationWithBlock(stop), method_getTypeEncoding(method))
    }

    /// "Open SyncBar at login" is a real setting of this Mac, whatever else is made up.
    private static func leaveLoginItemsAlone() {
        for name in ["registerAndReturnError:", "unregisterAndReturnError:"] {
            guard let method = class_getInstanceMethod(SMAppService.self, NSSelectorFromString(name)) else {
                say("✗ the login items may change")
                continue
            }
            let nothing: @convention(block) (SMAppService, UnsafeMutableRawPointer?) -> Bool = { _, _ in true }
            method_setImplementation(method, imp_implementationWithBlock(nothing))
        }
    }

    private static func stayBehind() {
        // The class is private, so its name is a mangled one.
        var count: UInt32 = 0
        let classes = UnsafeBufferPointer(start: objc_copyClassList(&count), count: Int(count))
        let panels = classes.filter { String(cString: class_getName($0)).hasSuffix("PanelWindow") && class_getSuperclass($0) == NSPanel.self }
        if panels.isEmpty { say("✗ quiet: the panel may take the keyboard") }
        for panel in panels {
            guard let method = class_getInstanceMethod(panel, #selector(getter: NSWindow.canBecomeKey)) else { continue }
            let never: @convention(block) (NSWindow) -> Bool = { _ in false }
            class_replaceMethod(panel, #selector(getter: NSWindow.canBecomeKey), imp_implementationWithBlock(never), method_getTypeEncoding(method))
        }
        // macOS doesn't always turn down an app that wants to become the active one.
        if let method = class_getInstanceMethod(NSApplication.self, NSSelectorFromString("activate")) {
            let stay: @convention(block) (NSApplication) -> Void = { _ in }
            method_setImplementation(method, imp_implementationWithBlock(stay))
        } else { say("✗ quiet: the app may become active") }
        let timer = Timer(timeInterval: 0.03, repeats: true) { _ in
            MainActor.assumeIsolated {
                for window in NSApp.windows where window.isVisible && window.level.rawValue >= 0 && !window.className.contains("StatusBar") {
                    window.level = NSWindow.Level(-1)
                    window.orderBack(nil)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func perform(_ command: String, _ argument: String, output: String) async {
        switch command {
        case "wait": try? await Task.sleep(for: .seconds(Double(argument) ?? 0.5))
        case "await":
            // Waits for something to appear, up to half a minute.
            let start = ContinuousClock.now
            while Element.find(argument) == nil, .now - start < .seconds(30) { try? await Task.sleep(for: .milliseconds(250)) }
            say(Element.find(argument).map { "after \(ContinuousClock.now - start): \($0.summary)" } ?? "✗ await: “\(argument)” never appeared")
        case "press", "menu":
            guard let element = Element.find(argument) else { return say("✗ \(command): nothing called “\(argument)”") }
            say("\(command) \(element.summary)")
            later { if let error = element.perform(command == "press" ? kAXPressAction : kAXShowMenuAction) { say("✗ \(error)") } }
            await settle()
        case "click", "rightclick":
            guard let element = Element.find(argument) else { return say("✗ \(command): nothing called “\(argument)”") }
            guard let (window, point) = element.place else { return say("✗ \(command): “\(argument)” has no place on screen") }
            say("\(command) \(element.summary) at \(Int(point.x)),\(Int(point.y)) in “\(window.title)”")
            send(command == "click" ? [.leftMouseDown, .leftMouseUp] : [.rightMouseDown, .rightMouseUp], to: window, at: point)
            await settle()
        case "pick":
            // The next open panels aren't shown, but answered with this folder.
            answerOpenPanels(with: URL(filePath: argument, directoryHint: .isDirectory))
        case "drop":
            // Lets go of a file above something, as if it had been dragged there from Finder.
            let parts = argument.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2, let element = Element.find(parts[0]), let (window, point) = element.place else { return say("✗ drop: no place called “\(argument)”") }
            say("drop on \(element.summary): \(FakeDrag(URL(filePath: parts[1]), window: window, at: point).drop())")
            await settle()
        case "set", "enter":
            // set Server=example.com
            let parts = argument.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2, let element = Element.find(parts[0], role: kAXTextFieldRole) else { return say("✗ \(command): no text field “\(argument)”") }
            say("\(command) \(element.summary) to “\(parts[1])”\(element.set(parts[1], confirms: command == "set").map { ": ✗ \($0)" } ?? "")")
            await settle()
        case "select":
            // A row of a list or sidebar.
            guard let row = Element.find(argument, role: kAXStaticTextRole)?.row else { return say("✗ select: no row “\(argument)”") }
            say("select \(argument)\(row.select().map { ": ✗ \($0)" } ?? "")")
            await settle()
        case "status":
            // Prints what the menu bar icon says for some seconds, whenever it changes.
            let start = ContinuousClock.now
            var last = ""
            while .now - start < .seconds(Double(argument) ?? 10) {
                let label = Element.statusItem?.spoken ?? "no icon"
                if label != last { say("\((ContinuousClock.now - start).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1)))): \(label)") }
                last = label
                try? await Task.sleep(for: .milliseconds(100))
            }
        case "contextmenu":
            // Lists what a right-click would offer, without opening it.
            guard let element = Element.find(argument), let (window, point) = element.place else { return say("✗ contextmenu: nothing called “\(argument)”") }
            let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            var view = window.contentView?.hitTest(window.contentView!.superview!.convert(point, from: nil)), menu: NSMenu?
            while let current = view, menu == nil {
                menu = current.menu(for: event)
                view = current.superview
            }
            menu?.delegate?.menuNeedsUpdate?(menu!)
            say("contextmenu \(argument): \(menu.map { $0.items.map { $0.isSeparatorItem ? "—" : $0.title }.joined(separator: " | ") } ?? "none")")
        case "disclose":
            // Opens every folded section. Their triangles have no names.
            let triangles = Element.all(role: kAXDisclosureTriangleRole).filter { $0.isOff }
            say("disclose \(triangles.count)")
            for triangle in triangles { later { if let error = triangle.perform(kAXPressAction) { say("✗ \(error)") } } }
            await settle()
        case "height":
            // Makes the front window taller, to see a long page at once.
            guard let window = NSApp.orderedWindows.first(where: { $0.isVisible && $0.styleMask.contains(.titled) }), let height = Double(argument) else { return say("✗ height: no window") }
            window.setContentSize(NSSize(width: window.contentLayoutRect.width, height: height))
            await settle()
        case "close", "raise":
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.title == argument }) else { return say("✗ \(command): no window “\(argument)”") }
            // Quiet windows open behind those that are there already.
            later { command == "close" ? window.performClose(nil) : window.orderFrontRegardless() }
            await settle()
        case "key":
            key(argument)
            await settle()
        case "type":
            for character in argument { NSApp.sendEvent(keyEvent(String(character), 0, [])) }
            await settle()
        case "tree": for root in Element.roots { root.dump(0) }
        case "state": state()
        case "shot": shoot(argument, into: output)
        default: say("✗ don’t know how to \(command)")
        }
    }

    /// Open panels belong to another process, which can't be driven from here.
    private static func answerOpenPanels(with url: URL) {
        func replace(_ selector: Selector, _ block: Any) {
            guard let method = class_getInstanceMethod(NSOpenPanel.self, selector) else { return }
            class_replaceMethod(NSOpenPanel.self, selector, imp_implementationWithBlock(block), method_getTypeEncoding(method))
        }
        let begin: @convention(block) (NSSavePanel, @escaping (Int) -> Void) -> Void = { _, done in done(NSApplication.ModalResponse.OK.rawValue) }
        let sheet: @convention(block) (NSSavePanel, NSWindow, @escaping (Int) -> Void) -> Void = { _, _, done in done(NSApplication.ModalResponse.OK.rawValue) }
        let answer: @convention(block) (NSSavePanel) -> NSURL = { _ in url as NSURL }
        replace(#selector(NSSavePanel.begin(completionHandler:)), begin)
        replace(#selector(NSSavePanel.beginSheetModal(for:completionHandler:)), sheet)
        replace(#selector(getter: NSSavePanel.url), answer)
        say("open panels answer \(url.path(percentEncoded: false))")
    }

    private static func say(_ text: String) {
        // Started by ssh, the first line on standard output is the answer to its question.
        let output = ProcessInfo.processInfo.environment["SYNCBAR_ASKPASS"] == nil ? stdout : stderr
        fputs(text + "\n", output)
        fflush(output)
    }
    private static func settle() async { try? await Task.sleep(for: .milliseconds(450)) }

    /// Menus and dialogs keep their caller waiting. From the run loop, unlike from the main queue, they leave
    /// everything else running.
    private static func later(_ action: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated(action) }
    }

    private static func send(_ types: [NSEvent.EventType], to window: NSWindow, at point: CGPoint) {
        for type in types {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
            if let event { NSApp.postEvent(event, atStart: false) }
        }
    }

    private static func keyEvent(_ characters: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: NSApp.keyWindow?.windowNumber ?? 0,
                         context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
    }
    private static func key(_ name: String) {
        var parts = name.split(separator: "+").map(String.init)
        let last = parts.removeLast()
        var modifiers: NSEvent.ModifierFlags = []
        if parts.contains("cmd") { modifiers.insert(.command) }
        if parts.contains("shift") { modifiers.insert(.shift) }
        if parts.contains("opt") { modifiers.insert(.option) }
        let known: [String: (String, UInt16)] = ["esc": ("\u{1b}", 53), "return": ("\r", 36), "tab": ("\t", 48), "space": (" ", 49), "down": ("\u{F701}", 125), "up": ("\u{F700}", 126)]
        let (characters, code) = known[last] ?? (last, 0)
        NSApp.postEvent(keyEvent(characters, code, modifiers), atStart: false)
        say("key \(name) to “\(NSApp.keyWindow?.title ?? "no window")”")
    }

    private static func state() {
        let policy = switch NSApp.activationPolicy() { case .regular: "regular"; case .accessory: "accessory"; default: "other" }
        say("state: \(policy)\(NSApp.isActive ? ", active" : ""), key window “\(NSApp.keyWindow?.title ?? "none")”, in front \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
        for window in NSApp.windows where window.isVisible {
            say("  “\(window.title)” \(type(of: window)) \(Int(window.frame.minX)),\(Int(window.frame.minY)) \(Int(window.frame.width))×\(Int(window.frame.height)) level \(window.level.rawValue)\(window.isKeyWindow ? " key" : "")\(window.isSheet ? " sheet" : "")")
        }
    }

    private static func shoot(_ name: String, into output: String) {
        for window in NSApp.windows where window.isVisible && window.frame.width > 60 && window.frame.height > 40 && window.windowNumber > 0 {
            let kind = window.isSheet ? "sheet" : window.title.isEmpty ? "untitled" : window.title.lowercased().replacing(" ", with: "-")
            let file = "\(output)/\(name)-\(kind)-\(window.windowNumber).png"
            let camera = Process()
            camera.executableURL = URL(filePath: "/usr/sbin/screencapture")
            camera.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", file]
            try? camera.run()
            camera.waitUntilExit()
            say("shot \(file)")
        }
    }
}

/// Something on screen as assistive software sees it.
@MainActor
private struct Element {
    let ref: AXUIElement

    private func attribute(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(ref, name as CFString, &value) == .success ? value : nil
    }
    private func text(_ name: String) -> String { (attribute(name) as? String) ?? "" }
    private var children: [Element] { ((attribute(kAXChildrenAttribute) as? [AXUIElement]) ?? []).map(Element.init) }
    private var isEnabled: Bool { (attribute(kAXEnabledAttribute) as? Bool) ?? true }
    private var labels: [String] { [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXIdentifierAttribute].map(text) + [value, caption] }
    /// The text next to a field that names it.
    private var caption: String { attribute(kAXTitleUIElementAttribute).map { Element(ref: $0 as! AXUIElement).value } ?? "" }
    private var value: String { attribute(kAXValueAttribute).map { "\($0)" } ?? "" }

    var summary: String {
        let value = value.count > 100 ? String(value.prefix(100)) + "…" : value
        return ([text(kAXRoleAttribute)] + [caption, text(kAXTitleAttribute), text(kAXDescriptionAttribute), value, text(kAXHelpAttribute)].filter { !$0.isEmpty }.map { "“\($0)”" } + (isEnabled ? [] : ["(disabled)"])).joined(separator: " ")
    }

    static var roots: [Element] {
        let app = Element(ref: AXUIElementCreateApplication(getpid()))
        var found: [Element] = []
        if let bar = app.attribute("AXExtrasMenuBar") { found.append(Element(ref: bar as! AXUIElement)) }
        found += ((app.attribute(kAXWindowsAttribute) as? [AXUIElement]) ?? []).map(Element.init)
        // Open menus aren't windows. The menu bar only matters when asked for.
        found += app.children.filter { $0.text(kAXRoleAttribute) == kAXMenuRole }
        if let bar = app.attribute(kAXMenuBarAttribute) { found.append(Element(ref: bar as! AXUIElement)) }
        return found
    }

    /// What can be pressed comes before mere text of the same name. The frontmost window comes first.
    static func find(_ label: String, role: String? = nil) -> Element? {
        var found: [Element] = []
        // "Documents*" stands for everything that starts like that.
        let matches: (String) -> Bool = label.hasSuffix("*") ? { $0.hasPrefix(label.dropLast()) } : { $0 == label }
        for root in roots { root.walk { if $0.labels.contains(where: matches), role == nil || $0.text(kAXRoleAttribute) == role { found.append($0) } } }
        let pressable = found.filter { $0.isEnabled && $0.actions.contains(kAXPressAction) }
        // The text next to a switch says that it can be pressed, too, but nothing happens.
        return pressable.first { $0.text(kAXRoleAttribute) != kAXStaticTextRole } ?? pressable.first ?? found.first
    }

    static func all(role: String) -> [Element] {
        var found: [Element] = []
        for root in roots { root.walk { if $0.text(kAXRoleAttribute) == role { found.append($0) } } }
        return found
    }
    var isOff: Bool { (attribute(kAXValueAttribute) as? Int) == 0 }

    static var statusItem: Element? {
        let app = Element(ref: AXUIElementCreateApplication(getpid()))
        return app.attribute("AXExtrasMenuBar").flatMap { Element(ref: $0 as! AXUIElement).children.first }
    }
    var spoken: String { value.isEmpty ? text(kAXDescriptionAttribute) : value }

    /// The table row it is in.
    var row: Element? {
        var current: Element? = self
        while let element = current, element.text(kAXRoleAttribute) != kAXRowRole { current = element.attribute(kAXParentAttribute).map { Element(ref: $0 as! AXUIElement) } }
        return current
    }
    func select() -> String? {
        let result = AXUIElementSetAttributeValue(ref, kAXSelectedAttribute as CFString, true as CFBoolean)
        return result == .success ? nil : "failed with \(result.rawValue)"
    }

    private func walk(_ depth: Int = 0, _ visit: (Element) -> Void) {
        visit(self)
        guard depth < 40 else { return }
        for child in children { child.walk(depth + 1, visit) }
    }

    func dump(_ depth: Int) {
        guard depth > 0 || text(kAXRoleAttribute) != kAXMenuBarRole || self.children.count == 1 else { return }
        print(String(repeating: "  ", count: depth) + summary + (isDead ? " ✗ can’t be pressed" : ""))
        guard depth < 40 else { return }
        for child in children { child.dump(depth + 1) }
    }

    /// Works with the mouse at most.
    private var isDead: Bool {
        [kAXCheckBoxRole, kAXRadioButtonRole, kAXButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole].contains(text(kAXRoleAttribute)) && isEnabled && !actions.contains(kAXPressAction) && !actions.contains(kAXShowMenuAction)
    }

    func set(_ value: String, confirms: Bool) -> String? {
        AXUIElementSetAttributeValue(ref, kAXFocusedAttribute as CFString, true as CFBoolean)
        let result = AXUIElementSetAttributeValue(ref, kAXValueAttribute as CFString, value as CFString)
        if confirms { AXUIElementPerformAction(ref, kAXConfirmAction as CFString) }
        return result == .success ? nil : "failed with \(result.rawValue)"
    }

    private var actions: [String] {
        var names: CFArray?
        return AXUIElementCopyActionNames(ref, &names) == .success ? (names as? [String]) ?? [] : []
    }
    func perform(_ action: String) -> String? {
        let result = AXUIElementPerformAction(ref, action as CFString)
        return result == .success ? nil : "\(action) failed with \(result.rawValue), possible: \(actions.joined(separator: ", "))"
    }

    /// The window it is in and its middle there.
    var place: (NSWindow, CGPoint)? {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let position = attribute(kAXPositionAttribute), let extent = attribute(kAXSizeAttribute),
              AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(extent as! AXValue, .cgSize, &size) else { return nil }
        // Accessibility counts from the top of the main display, AppKit from its bottom.
        let point = CGPoint(x: origin.x + size.width / 2, y: NSScreen.screens[0].frame.maxY - origin.y - size.height / 2)
        guard let window = NSApp.orderedWindows.first(where: { $0.isVisible && $0.frame.contains(point) }) ?? NSApp.windows.first(where: { $0.isVisible && $0.frame.contains(point) }) else { return nil }
        return (window, window.convertPoint(fromScreen: point))
    }
}

/// What a view gets to see of a file that is dragged onto it from another app.
private final class FakeDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingDestinationWindow: NSWindow?
    let draggingLocation: NSPoint
    var draggingSourceOperationMask: NSDragOperation { [.copy, .link, .generic] }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    let draggingSequenceNumber = Int.random(in: 1...10_000)
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    /// Not public: views that don't care about movements repeat their first answer this way.
    @objc(_lastDragDestinationOperation) private var lastOperation: NSDragOperation = []

    init(_ file: URL, window: NSWindow, at point: NSPoint) {
        draggingDestinationWindow = window
        draggingLocation = point
        super.init()
        draggingPasteboard.writeObjects([file as NSURL])
    }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {
        var stop = ObjCBool(false)
        for (index, item) in (draggingPasteboard.readObjects(forClasses: classes, options: searchOptions) ?? []).enumerated() where !stop.boolValue {
            guard let writer = item as? any NSPasteboardWriting else { continue }
            block(NSDraggingItem(pasteboardWriter: writer), index, &stop)
        }
    }

    /// Asks the innermost view that takes this kind of thing, as AppKit does. In SwiftUI that is one of its own,
    /// which clicks go right through.
    func drop() -> String {
        defer { draggingPasteboard.releaseGlobally() }
        func takers(in view: NSView) -> [NSView] {
            guard !view.isHiddenOrHasHiddenAncestor, view.convert(view.bounds, to: nil).contains(draggingLocation) else { return [] }
            return (draggingPasteboard.canReadItem(withDataConformingToTypes: view.registeredDraggedTypes.map(\.rawValue)) ? [view] : []) + view.subviews.flatMap(takers)
        }
        guard let view = draggingDestinationWindow?.contentView.flatMap({ takers(in: $0).last }) else { return "✗ nothing there takes files" }
        lastOperation = view.draggingEntered(self)
        guard lastOperation != [] else { return "✗ refused by \(type(of: view))" }
        _ = view.draggingUpdated(self)
        guard view.prepareForDragOperation(self), view.performDragOperation(self) else { return "✗ not accepted by \(type(of: view))" }
        view.concludeDragOperation(self)
        return "accepted by \(type(of: view)) of \(Int(view.frame.width)) × \(Int(view.frame.height))"
    }
}
