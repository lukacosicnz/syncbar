import SwiftUI
import SyncCore

struct GeneralPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        PaneForm {
            LoginItemSection()

            Section("Menu bar") {
                MenuBarStylePicker(style: $model.settings.menuBarStyle)
                Picker(selection: $model.settings.showsSpeedInBits) {
                    Text(verbatim: "MB/s").tag(false)
                    Text(verbatim: "Mbit/s").tag(true)
                } label: {
                    Text("Show speeds in")
                    Text("Internet plans are sold in Mbit/s. Files are measured in MB: 1 MB/s is 8 Mbit/s.")
                }
            }

            Section("Energy") {
                ExplainedToggle("Keep this Mac awake while syncing",
                                "Only while it’s plugged in. The display still turns off, and closing the lid still puts it to sleep.",
                                isOn: $model.settings.keepsMacAwake)
            }
        }
    }
}

private struct LoginItemSection: View {
    @State private var loginItem = LoginItem.shared

    var body: some View {
        Section {
            Toggle("Open SyncBar at login", isOn: Binding { loginItem.isEnabled } set: { loginItem.set($0) })
            if loginItem.needsApproval {
                NoticeRow(look: .symbol("exclamationmark.triangle.fill", .caution), title: Text("macOS keeps SyncBar from opening"),
                          message: Text("Turn it on under System Settings › General › Login Items & Extensions.")) {
                    Button("Open Login Items…") { loginItem.openSystemSettings() }
                }
            } else if let message = loginItem.errorMessage {
                NoticeRow(look: .symbol("exclamationmark.triangle.fill", .caution), title: Text("Couldn’t change this"), message: Text(message))
            }
        } footer: {
            Text("SyncBar only shows and controls syncing. Syncthing does the work and runs on its own, so your files keep syncing when you quit SyncBar.")
        }
        .refreshedWhenActive { loginItem.refresh() }
    }
}

extension View {
    /// Runs `action` when the view appears and each time the app becomes active again, for anything the person
    /// may have changed in System Settings in the meantime.
    func refreshedWhenActive(_ action: @escaping () async -> Void) -> some View {
        task { await action() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await action() } }
    }
}
