import SwiftUI
import SyncCore

struct NotificationsPane: View {
    @Environment(AppModel.self) private var model
    @State private var access = NotificationAccess.shared

    init(access: NotificationAccess = .shared) { _access = State(initialValue: access) }

    var body: some View {
        @Bindable var model = model
        PaneForm {
            NotificationAccessSection(access: access)
            Section("Notify me when") {
                ExplainedToggle("Something needs attention", "A folder can’t be read, files can’t sync, or the disk is full.", isOn: $model.settings.notifications.problems)
                ExplainedToggle("A server goes offline", "It can’t be reached for a while, and changes are waiting.", isOn: $model.settings.notifications.serverOffline)
                ExplainedToggle("A device or folder asks to join", "A new device wants to connect, or a server offers a folder.", isOn: $model.settings.notifications.requests)
                ExplainedToggle("A file has two versions", "It was changed in two places at once, so both versions were kept.", isOn: $model.settings.notifications.conflicts)
                ExplainedToggle("Syncing finishes", "Everything is in sync again after a longer transfer.", isOn: $model.settings.notifications.finished)
            }
            .disabled(access.state == .denied)
        }
        .refreshedWhenActive { await access.refresh() }
    }
}

/// What macOS allows. Takes up no room when everything is fine.
private struct NotificationAccessSection: View {
    var access: NotificationAccess

    var body: some View {
        switch access.state {
        case .denied:
            Section {
                NoticeRow(look: .symbol("bell.slash.fill", .caution), title: Text("macOS blocks notifications from SyncBar"),
                          message: Text("Turn on “Allow notifications” for SyncBar in System Settings.")) {
                    Button("Open Notification Settings…") { Links.open(Links.notifications) }
                }
            }
        case .notAsked:
            Section {
                NoticeRow(look: .symbol("bell.badge.fill", .active), title: Text("Notifications are off until you allow them"), message: Text("macOS asks once.")) {
                    Button("Allow Notifications…") { Task { await access.request() } }
                }
            }
        case .allowed, .unknown:
            EmptyView()
        }
    }
}
