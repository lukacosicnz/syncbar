import SyncCore
import UserNotifications

/// Shows what `AnnouncementPlanner` finds worth a notification, and takes it back when it no longer applies.
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private static let key = "notices"

    private let model: AppModel
    private let defaults: UserDefaults
    private let isWatching: () -> Bool
    private let open: (Announcement.Destination, String?) -> Void
    private let center = UNUserNotificationCenter.current()
    private var planner: AnnouncementPlanner
    private var clock: Task<Void, Never>?
    /// Not shown yet. The first time, macOS asks whether that's allowed, and the answer can take a while.
    private var waiting: [String: Announcement] = [:]

    /// - Parameters:
    ///   - isWatching: whether the user sees the state of things anyway.
    ///   - open: called when a notification is clicked.
    init(model: AppModel, defaults: UserDefaults, isWatching: @escaping () -> Bool, open: @escaping (Announcement.Destination, String?) -> Void) {
        self.model = model
        self.defaults = defaults
        self.isWatching = isWatching
        self.open = open
        planner = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(AnnouncementPlanner.self, from: $0) } ?? AnnouncementPlanner()
        super.init()
        center.delegate = self
        follow { [weak self] in self?.update() }
        // Some things become worth mentioning just by lasting.
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20), tolerance: .seconds(10))
                self?.update()
            }
        }
    }

    private func update() {
        let before = planner
        let plan = planner.update(model.snapshot, settings: model.settings.notifications, isWatching: isWatching())
        if planner != before { defaults.set(try? JSONEncoder().encode(planner), forKey: Self.key) }
        guard !plan.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: plan.withdraw)
        for id in plan.withdraw { waiting[id] = nil }
        guard !plan.show.isEmpty else { return }
        for notice in plan.show { waiting[notice.id] = notice }
        Task {
            // macOS asks the first time there is something to show, which is when the question makes sense.
            let isAllowed = (try? await center.requestAuthorization(options: .alert)) == true
            let notices = waiting.values
            waiting = [:]
            guard isAllowed else { return }
            for notice in notices { try? await center.add(request(for: notice)) }
        }
    }

    private func request(for notice: Announcement) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.message
        var info: [AnyHashable: Any] = ["destination": notice.destination.rawValue]
        if let folderID = notice.folderID { info["folderID"] = folderID }
        content.userInfo = info
        return UNNotificationRequest(identifier: notice.id, content: content, trigger: nil)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .list] }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let destination = (info["destination"] as? String).flatMap(Announcement.Destination.init) ?? .panel
        let folderID = info["folderID"] as? String
        await MainActor.run { open(destination, folderID) }
    }
}
