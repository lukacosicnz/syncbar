import Foundation

extension ServerSetupError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .hostNotFound(let host): "There’s no server with the name “\(host)”."
        case .unreachable(let reason): "The server can’t be reached. \(reason)"
        case .loginFailed: "The server didn’t accept the login."
        case .hostKeyChanged: "The identity of this server has changed since the last connection."
        case .hostKeyRejected: "The identity of the server wasn’t confirmed, so the connection was closed."
        case .unsupportedSystem(let system): "The server runs \(system), and Syncthing can’t be set up on that automatically."
        case .missingTool(let tool): "The server doesn’t have “\(tool)”, which is needed to install Syncthing."
        case .downloadFailed(let reason): "Syncthing couldn’t be downloaded. \(reason)"
        case .checksumMismatch: "The downloaded copy of Syncthing isn’t the original, so it wasn’t installed."
        case .notEnoughSpace: "There isn’t enough free space on the server."
        case .serviceFailed(let reason): "Syncthing is installed on the server, but it doesn’t start. It says: \(reason)"
        case .cancelled: "The setup was canceled."
        case .failed(_, let message): message
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .hostNotFound:
            "Check the spelling. If the name only exists in your own network or VPN, make sure this Mac is connected to it."
        case .unreachable:
            "Check the address and the port, and that the server is switched on. If it’s in your local network, SyncBar also needs permission in System Settings › Privacy & Security › Local Network."
        case .loginFailed:
            "Check the user name and the password. If the server only accepts keys, add the public key of this Mac to it first."
        case .hostKeyChanged:
            "That’s normal if the server was reinstalled or its address now belongs to another one. In that case, run “ssh-keygen -R” with the address of the server in Terminal, then try again. If you didn’t expect it, don’t continue: somebody may be intercepting the connection."
        case .hostKeyRejected:
            "Connect to the server once with ssh in Terminal and compare the fingerprint it shows with the one from your hosting provider. Then try again."
        case .unsupportedSystem:
            "It works on Linux and macOS with common processors. On anything else, install Syncthing yourself and add the server by its device ID."
        case .missingTool(let tool):
            "Install “\(tool)” with the package manager of the server, then try again."
        case .downloadFailed:
            "Check the internet connection of this Mac, then try again."
        case .checksumMismatch:
            "Try again. If it happens every time, something between you and GitHub changes the download, such as a company firewall."
        case .notEnoughSpace:
            "Syncthing itself needs about 200 MB in the home folder. Free up some space, then try again."
        case .serviceFailed:
            "The details show the end of its log. Once the cause is fixed, try again: the setup continues where it stopped."
        case .cancelled:
            "You can start it again at any time. It continues where it stopped."
        case .failed:
            nil
        }
    }
}
