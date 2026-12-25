import AppKit
import ServerSetup

/// Asks the user what ssh wants to know.
///
/// ssh starts a second copy of this program for that, with the question as its argument, and reads the answer
/// from its output. The answer goes to ssh and nowhere else: it is never stored or logged.
enum AskPass {
    static var isRequested: Bool { ProcessInfo.processInfo.environment["SYNCBAR_ASKPASS"] != nil }

    static func run() -> Never {
        let prompt = CommandLine.arguments.dropFirst().joined(separator: " ")
        let environment = ProcessInfo.processInfo.environment
        let question = SSHQuestion(prompt: prompt, hint: environment["SSH_ASKPASS_PROMPT"])
        let isRepeated = SSHQuestion.isRepeated(prompt, notes: URL(filePath: environment["SYNCBAR_ASKPASS"] ?? "/dev/null"))
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.delegate = quitting
        app.mainMenu = MainMenu.forTextEntry()
        app.finishLaunching()
        exitWithParent()

        let dialog = Dialog(question, prompt: prompt, isRepeated: isRepeated)
        app.activate(ignoringOtherApps: true)
        guard let answer = dialog.run() else { giveUp() }
        print(answer)
        exit(0)
    }

    /// Quitting means "Cancel" as well. An app that quits normally ends with 0, and to ssh that is a "yes".
    private final class Quitting: NSObject, NSApplicationDelegate {
        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { giveUp() }
    }
    private static let quitting = Quitting()

    /// Without an answer ssh would ask again, up to three times. "Cancel" means that it should stop.
    private static func giveUp() -> Never {
        let parent = getppid()
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = Int(max(0, proc_pidpath(parent, &path, UInt32(path.count))))
        if String(decoding: path.prefix(length).map(UInt8.init(bitPattern:)), as: UTF8.self).hasSuffix("/ssh") { kill(parent, SIGTERM) }
        exit(1)
    }

    /// When the attempt is given up, ssh is gone but this window would stay and ask on behalf of nobody.
    private static func exitWithParent() {
        let timer = Timer(timeInterval: 0.5, repeats: true) { _ in if getppid() == 1 { exit(1) } }
        RunLoop.main.add(timer, forMode: .common)
    }

    private struct Dialog {
        private let alert = NSAlert()
        private var field: NSTextField?
        /// What pressing the button means to ssh when there is nothing to fill in.
        private var fixedAnswer: String?

        /// - Parameter prompt: ssh's own words.
        init(_ question: SSHQuestion, prompt: String, isRepeated: Bool) {
            alert.icon = NSApp.applicationIconImage
            switch question {
            case .password(let account):
                alert.messageText = account.map { "Enter the password for “\($0)”" } ?? "Enter your password for the server"
                alert.informativeText = isRepeated ? "The last one wasn’t accepted. Check it and try again." : "It’s used once, to log in with ssh, and isn’t saved."
                field = NSSecureTextField()
                addButtons("Log In")
            case .passphrase(let key):
                alert.messageText = "Enter the passphrase for the key “\(key)”"
                alert.informativeText = isRepeated ? "The last one didn’t unlock the key. Check it and try again." : "It’s used once, to log in with ssh, and isn’t saved."
                field = NSSecureTextField()
                addButtons("Unlock")
            case .other(let prompt, let isSecret):
                alert.messageText = isRepeated ? "The server didn’t accept that. Try again" : "To log you in, the server needs to know more"
                alert.informativeText = prompt
                field = isSecret ? NSSecureTextField() : NSTextField()
                addButtons("Continue")
            case .newServer(let host, let fingerprint):
                alert.messageText = host.isEmpty ? "Connect to this server for the first time?" : "Connect to “\(host)” for the first time?"
                // Nobody should agree without seeing the fingerprint. If ssh has put it in a new way, it's still in there.
                alert.informativeText = fingerprint == nil ? prompt : "This Mac hasn’t connected to it before. To be sure that it’s really your server, compare its fingerprint with the one your hosting provider or the server itself shows."
                alert.accessoryView = fingerprint.map(Self.fingerprintLabel)
                fixedAnswer = "yes"
                addButtons("Connect")
            case .confirmation(let text):
                alert.messageText = "Allow ssh to continue?"
                alert.informativeText = text
                fixedAnswer = "yes"
                addButtons("Allow")
            case .notice(let text):
                alert.messageText = "ssh is waiting for you"
                alert.informativeText = text
                fixedAnswer = ""
                alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1B}"
            }
            if let field {
                field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
                alert.accessoryView = field
                alert.window.initialFirstResponder = field
            }
            alert.window.level = .modalPanel
            // Otherwise ⌘Q does nothing, and the question keeps the user from logging out.
            alert.window.preventsApplicationTerminationWhenModal = false
        }

        /// As text of the alert it would get a hyphen where it wraps, which looks like a part of it.
        private static func fingerprintLabel(_ fingerprint: String) -> NSView {
            let label = NSTextField(wrappingLabelWithString: fingerprint)
            label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            label.lineBreakMode = .byCharWrapping
            label.isSelectable = true
            label.setAccessibilityLabel("Fingerprint")
            label.frame = NSRect(origin: .zero, size: label.sizeThatFits(NSSize(width: 260, height: 200)))
            return label
        }

        private func addButtons(_ title: String) {
            alert.addButton(withTitle: title)
            alert.addButton(withTitle: "Cancel")
        }

        func run() -> String? {
            let response = alert.runModal()
            // A notice only has one button, and pressing it means giving up.
            guard response == .alertFirstButtonReturn, alert.buttons.count > 1 else { return nil }
            return fixedAnswer ?? field?.stringValue ?? ""
        }
    }
}
