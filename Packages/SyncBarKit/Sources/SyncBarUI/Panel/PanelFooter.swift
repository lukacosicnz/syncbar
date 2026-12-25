import AppKit
import SwiftUI
import SyncCore

struct PanelFooter: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router

    var body: some View {
        HStack(spacing: 4) {
            Button("Settings", systemImage: "gearshape") { router.openSettings(.general) }.help("Open Settings (⌘,)")
            Button("Activity", systemImage: "list.bullet") { router.openActivity(.recent) }.help("See everything that was synced")
            Spacer()
            Menu("More", systemImage: "ellipsis") { MoreMenu() }.menuStyle(.button).menuIndicator(.hidden).labelStyle(.iconOnly).fixedSize().help("More")
        }
        .buttonStyle(FooterButtonStyle())
        .padding(.horizontal, 2)
    }
}

private struct FooterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration) }

    private struct Look: View {
        var configuration: Configuration
        @State private var isHovered = false
        var body: some View {
            configuration.label
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isHovered || configuration.isPressed ? .primary : .secondary)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(.primary.opacity(configuration.isPressed ? 0.16 : isHovered ? 0.09 : 0), in: .capsule)
                .contentShape(.capsule)
                .onHover { isHovered = $0 }
        }
    }
}

/// Everything else, also used for the right-click menu of the menu bar icon.
struct MoreMenu: View {
    /// The panel has buttons for the app's windows right next to this menu, the icon doesn't.
    var showsWindows = false
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router

    var body: some View {
        let engine = model.snapshot.engine
        let isScheduled = model.snapshot.isSlowModeActive && model.settings.slowMode.usesSchedule && !model.settings.slowMode.isOn
        if engine.isRunning {
            if model.snapshot.pause != nil || model.primaryAction == .resume { Button("Resume Syncing") { Task { await model.resume() } } }
            else { Menu("Pause Syncing") { PauseChoices() }.disabled(model.snapshot.servers.isEmpty) }
            Button("Check for Changes Now") { Task { await model.rescan() } }.disabled(model.snapshot.folders.isEmpty)
            Toggle(isScheduled ? "Slow Mode (by Schedule)" : "Slow Mode", isOn: Binding { model.settings.slowMode.isOn || isScheduled } set: { model.settings.slowMode.isOn = $0 }).disabled(isScheduled)
            Divider()
        }
        if let url = engine.webInterface, engine.isRunning {
            Button("Open Web Interface") {
                router.closePanel()
                NSWorkspace.shared.open(url)
            }
        }
        if engine.canStartAndStop, engine.phase != .notInstalled {
            if engine.isRunning || engine.phase == .starting {
                Button("Restart Syncthing") { Task { await model.restartEngine() } }
                Button("Stop Syncthing") { Task { await model.stopEngine() } }
            } else {
                Button("Start Syncthing") { Task { await model.startEngine() } }
            }
        }
        Divider()
        if showsWindows {
            Button("Activity") { router.openActivity(.recent) }
            Button("Settings…") { router.openSettings(.general) }
            Divider()
        }
        Button("About SyncBar") { router.openSettings(.about) }
        // Said here because it surprises people used to apps that stop everything when they quit.
        Button(model.primaryAction == .pause ? "Quit SyncBar (Syncing Continues)" : "Quit SyncBar") { router.quit() }
    }
}
