import AppKit
import Observation
import UserNotifications

/// What macOS lets this app do with notifications. People change it in System Settings while the window is
/// open, so it is read again whenever the app becomes active.
@Observable
final class NotificationAccess {
    enum State: Equatable {
        case unknown
        /// macOS hasn't asked yet.
        case notAsked
        case allowed
        case denied
    }

    static let shared = NotificationAccess()

    private(set) var state: State

    init(state: State = .unknown) { self.state = state }

    func refresh() async {
        guard let center else { return }
        state = switch await center.notificationSettings().authorizationStatus {
        case .notDetermined: .notAsked
        case .denied: .denied
        default: .allowed
        }
    }

    /// Lets macOS ask. Refusing isn't an error: the pane then shows how to change it.
    func request() async {
        _ = try? await center?.requestAuthorization(options: [.alert, .sound])
        await refresh()
    }

    /// Asking for the notification center traps in a bare executable, such as the screenshot tool.
    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : .current()
    }
}
