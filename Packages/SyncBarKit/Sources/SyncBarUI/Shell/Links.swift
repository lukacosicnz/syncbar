import AppKit

/// Places outside the app that a button may lead to.
enum Links {
    static let fullDiskAccess = settings("com.apple.preference.security?Privacy_AllFiles")
    static let localNetwork = settings("com.apple.settings.PrivacySecurity.extension?privacy-localnetwork")
    static let storage = settings("com.apple.settings.Storage")
    static let notifications = settings("com.apple.Notifications-Settings.extension")
    static let syncthingDocumentation = URL(string: "https://docs.syncthing.net/")
    static let ignorePatternHelp = URL(string: "https://docs.syncthing.net/users/ignoring.html")
    static let syncthingReleases = URL(string: "https://github.com/syncthing/syncthing/releases")

    private static func settings(_ path: String) -> URL? { URL(string: "x-apple.systempreferences:" + path) }

    static func open(_ url: URL?) {
        if let url { NSWorkspace.shared.open(url) }
    }
}
