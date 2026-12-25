import Foundation

extension EngineError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .cancelled: "The installation was canceled."
        case .diskFull: "There isn’t enough free space on this Mac to install Syncthing."
        case .offline: "The download server can’t be reached."
        case .downloadFailed(let reason): "Syncthing couldn’t be downloaded. \(reason)"
        case .checksumMismatch: "The download of Syncthing arrived incomplete or damaged."
        case .untrustedSignature(let reason): "This copy of Syncthing can’t be trusted. \(reason)"
        case .notWritable(let path): "“\((path as NSString).abbreviatingWithTildeInPath)” can’t be written to."
        case .blockedInSystemSettings: "Syncthing isn’t allowed to run in the background."
        case .launchFailed(let reason): "macOS couldn’t start Syncthing. \(reason)"
        case .didNotStop: "Syncthing is still shutting down."
        case .configurationFailed(let reason): "Syncthing’s configuration couldn’t be changed. \(reason)"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .diskFull: "Make some room, then try again. Nothing was changed on this Mac."
        case .offline: "Check your internet connection, then try again."
        case .downloadFailed: "Nothing was changed on this Mac, so it’s safe to try again."
        case .checksumMismatch: "Nothing was installed. Try again. If it keeps happening, something on this network is changing downloads."
        case .untrustedSignature: "For your safety it won’t be started. Install Syncthing again to replace it with the official version."
        case .notWritable: "Make sure that the disk has free space and that you’re allowed to change this location in Finder, then try again."
        case .blockedInSystemSettings: "Open System Settings › General › Login Items & Extensions and turn it on under background activity. It may be listed as “Kastelo AB”, the company that signs Syncthing."
        case .launchFailed: "Try again. If that doesn’t help, restart your Mac or install Syncthing again. Your folders aren’t affected."
        case .didNotStop: "Closing a large database can take a while. Wait a minute, then try again."
        case .configurationFailed: "Your folders and files weren’t touched."
        }
    }
}
