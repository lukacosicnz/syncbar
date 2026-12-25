import AppKit
import SwiftUI
import SyncCore

/// Why the settings below can't be changed right now, and what to do about it. Empty while Syncthing is
/// running normally.
struct StatusNotice: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router
    @Environment(SettingsNavigator.self) private var navigator

    var body: some View {
        let snapshot = model.snapshot
        switch snapshot.engine.phase {
        case .running:
            if snapshot.pause != nil {
                Section {
                    NoticeRow(look: .symbol("pause.circle.fill", .neutral), title: Text(snapshot.headline), message: Text(snapshot.detail())) {
                        Button("Resume") { Task { await model.resume() } }.disabled(model.isRunning(.pausing))
                    }
                }
            } else if snapshot.options == nil {
                busy(Text("Waiting for Syncthing’s settings…"))
            }
        case .checking: busy(Text("Looking for Syncthing…"))
        case .starting: busy(Text("Syncthing is starting…"))
        case .stopping: busy(Text("Syncthing is stopping…"))
        case .notInstalled:
            Section {
                NoticeRow(look: .symbol("shippingbox.fill", .neutral), title: Text("Syncthing isn’t installed"),
                          message: Text("It does the actual syncing. These settings become available once it’s set up.")) {
                    Button("Set Up…") { router.openSetup(.engine) }
                }
            }
        case .stopped:
            Section {
                NoticeRow(look: .symbol("stop.circle.fill", .neutral), title: Text("Syncthing isn’t running"),
                          message: Text("Nothing syncs until it’s started, and settings that belong to it can’t be changed.")) {
                    Button("Start") { Task { await model.startEngine() } }.disabled(model.isRunning(.engine))
                }
            }
        case .failed(let failure):
            Section {
                NoticeRow(look: .symbol("exclamationmark.octagon.fill", .critical), title: Text(failure.headline), message: Text(failure.sentence)) {
                    EngineFailureActions(failure: failure)
                }
            }
        }
    }

    private func busy(_ title: Text) -> some View {
        Section { NoticeRow(look: .busy, title: title) }
    }
}

/// What helps when Syncthing can't start or can't be reached.
struct EngineFailureActions: View {
    var failure: EngineFailure
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router
    @Environment(SettingsNavigator.self) private var navigator

    var body: some View {
        // There, the address and the key are right below.
        if !isAboutOwnEngine || navigator.place.pane != .syncthing { buttons }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            switch failure {
            case .blockedInSystemSettings:
                Button("Open Login Items…") { LoginItem.shared.openSystemSettings() }
                start("Try Again")
            case .accessDenied, .notSyncthing, .unreachable:
                if isAboutOwnEngine {
                    Button("Check Connection…") { navigator.open(.syncthing) }
                } else {
                    start("Try Again")
                    log
                }
            case .notResponding:
                if model.snapshot.engine.canStartAndStop {
                    Button("Restart Syncthing") { Task { await model.restartEngine() } }.disabled(model.isRunning(.engine))
                }
                log
            case .portInUse:
                if isOurs {
                    Button("Use Another Port") { Task { await model.perform(.engine, failureTitle: "Couldn’t change the port") { try await $0.moveEngineToFreePort() } } }
                        .disabled(model.isRunning(.engine))
                }
                start("Try Again")
            case .binaryDamaged where isOurs:
                Button("Reinstall…") { router.openSetup(.engine) }
            case .configurationTooNew where isOurs:
                Button("Update…") { router.openSetup(.engine) }
            case .configurationInvalid:
                if let home = model.snapshot.engine.home {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([home.appending(path: "config.xml")]) }
                }
                start("Try Again")
                log
            default:
                start("Try Again")
                log
            }
        }
    }

    /// Somebody has entered the address and the key.
    private var isAboutOwnEngine: Bool {
        switch failure {
        case .accessDenied, .notSyncthing, .unreachable: model.settings.ownEngine != nil
        default: false
        }
    }
    /// Only the copy that SyncBar installed can be changed from here.
    private var isOurs: Bool { model.snapshot.engine.management == .standalone }

    private func start(_ title: LocalizedStringKey) -> some View {
        Button(title) { Task { await model.startEngine() } }.disabled(model.isRunning(.engine))
    }
    private var log: some View { Button("Show Log") { navigator.present(.log) } }
}

extension AppModel {
    /// Settings that Syncthing keeps can only be changed while it runs.
    var canEditSyncing: Bool { snapshot.engine.isRunning && snapshot.options != nil }
}
