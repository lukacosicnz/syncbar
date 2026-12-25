import EngineKit
import Foundation
import SyncCore

/// What the buttons at the bottom of the window do right now: one clear way forward in the middle and a
/// quiet alternative on either side.
struct SetupActions {
    struct Action {
        var title: LocalizedStringResource
        var isEnabled = true
        /// Answers to the Escape key.
        var isCancel = false
        var run: () -> Void
    }

    var primary: Action
    var leading: Action?
    var trailing: Action?
}

/// The states of the engine step, from the installation running in this window and from what Syncthing
/// itself is doing.
enum EngineStage: Equatable {
    case looking
    /// `keepsSettings`: an earlier Syncthing left its configuration behind, which the new one takes over.
    case offer(keepsSettings: Bool)
    case existing(ExistingEngine)
    case installing(InstallStep)
    case failed(InlineFailure)
    case stopped
    case starting
    case broken(EngineFailure)
    case running
}

extension SetupFlow {
    var engineStage: EngineStage {
        let engine = model.snapshot.engine
        if engine.phase == .running { return .running }
        // Says better than any error message what has to be done, and where.
        if engine.phase == .failed(.blockedInSystemSettings), !installation.isRunning { return .broken(.blockedInSystemSettings) }
        switch installation.phase {
        case .installing(let step): return .installing(step)
        case .starting: return .starting
        case .failed(let failure): return .failed(failure)
        case .idle: break
        }
        switch engine.phase {
        case .checking: return .looking
        case .notInstalled, .stopped:
            if engine.phase == .stopped, engine.management == .standalone { return .stopped }
            guard installation.hasLooked else { return .looking }
            guard let existing = installation.existing else { return engine.phase == .stopped ? .stopped : .offer(keepsSettings: false) }
            // Settings alone can't be started, and SyncBar's own copy uses the same ones.
            let canRun = existing.isRunning || existing.manager != .unknown
            return canRun && !installation.prefersOwnCopy ? .existing(existing) : .offer(keepsSettings: true)
        case .starting, .stopping: return .starting
        case .failed(let failure): return .broken(failure)
        case .running: return .running
        }
    }

    var actions: SetupActions {
        switch step {
        case .welcome: SetupActions(primary: .init(title: "Get Started") { self.advance() })
        case .engine: engineActions
        case .server: serverActions
        case .folder: folderActions
        case .done: SetupActions(primary: .init(title: "Done") { self.finish() })
        }
    }

    /// Leaves the step without finishing it.
    private var leave: SetupActions.Action {
        isSingleStep ? .init(title: "Cancel", isCancel: true) { self.close() } : .init(title: "Not Now") { self.close() }
    }

    private var engineActions: SetupActions {
        let back = isSingleStep ? leave : SetupActions.Action(title: "Back") { self.goBack() }
        let stop = SetupActions.Action(title: "Cancel", isCancel: true) { self.installation.cancel() }
        func start(_ title: LocalizedStringResource) -> SetupActions.Action { .init(title: title) { self.installation.start() } }

        let install = SetupActions.Action(title: "Install Syncthing") { self.installation.install() }
        switch engineStage {
        case .looking: return SetupActions(primary: .init(title: "Continue", isEnabled: false) {}, leading: back)
        case .starting: return SetupActions(primary: .init(title: "Starting…", isEnabled: false) {}, leading: installation.isRunning ? stop : back)
        case .offer: return SetupActions(primary: install, leading: back)
        case .existing(let engine):
            // A second copy next to one that is running would only get in its way.
            let own = SetupActions.Action(title: "Install a New Copy") { self.installation.prefersOwnCopy = true }
            return SetupActions(primary: start("Use This Syncthing"), leading: back, trailing: engine.isRunning ? nil : own)
        case .installing: return SetupActions(primary: .init(title: "Installing…", isEnabled: false) {}, leading: stop)
        case .failed:
            let again = SetupActions.Action(title: "Try Again") { self.model.snapshot.engine.phase == .notInstalled ? self.installation.install() : self.installation.start() }
            return SetupActions(primary: again, leading: back)
        case .stopped: return SetupActions(primary: start("Start Syncthing"), leading: back)
        case .broken(let failure): return repair(failure, start("Try Again"), back)
        case .running: return SetupActions(primary: .init(title: "Continue") { self.advance() })
        }
    }

    /// The most promising way out of a Syncthing that doesn't start.
    private func repair(_ failure: EngineFailure, _ again: SetupActions.Action, _ back: SetupActions.Action) -> SetupActions {
        // Someone else's copy can only be put right where it came from.
        let isOurs = model.snapshot.engine.management == .standalone
        switch failure {
        case .blockedInSystemSettings:
            return SetupActions(primary: .init(title: "Open System Settings…") { LoginItem.shared.openSystemSettings() }, leading: back, trailing: again)
        case .portInUse where isOurs:
            return SetupActions(primary: .init(title: "Use Another Port") { self.installation.useAnotherPort() }, leading: back, trailing: again)
        case .binaryDamaged where isOurs:
            return SetupActions(primary: .init(title: "Install Again") { self.installation.install() }, leading: back, trailing: again)
        case .configurationTooNew where isOurs:
            return SetupActions(primary: .init(title: "Update Syncthing") { self.installation.install() }, leading: back, trailing: again)
        default:
            return SetupActions(primary: again, leading: back)
        }
    }

    private var serverActions: SetupActions {
        let back = pairing.canReturn ? SetupActions.Action(title: "Back") { self.pairing.returnToPrevious() } : leave
        return switch pairing.phase {
        case .form where pairing.method == .ssh:
            SetupActions(primary: .init(title: "Set Up Server", isEnabled: pairing.request != nil && model.snapshot.engine.isRunning) { self.pairing.setUp() },
                         leading: back, trailing: .init(title: "Copy Commands…", isEnabled: model.snapshot.thisDevice != nil) { self.isShowingCommands = true })
        case .form:
            SetupActions(primary: .init(title: "Add Server", isEnabled: pairing.canAdd && model.snapshot.engine.isRunning) { Task { await self.pairing.addByID() } }, leading: back)
        case .settingUp:
            SetupActions(primary: .init(title: "Setting Up…", isEnabled: false) {}, leading: .init(title: "Cancel", isCancel: true) { self.pairing.cancel() }, trailing: details)
        case .failed:
            SetupActions(primary: .init(title: "Try Again") { self.pairing.retry() }, leading: .init(title: "Back") { self.pairing.backToForm() }, trailing: details)
        case .added(let id):
            // Nobody has to wait here: the connection comes up by itself, however long it takes.
            SetupActions(primary: .init(title: isSingleStep && !FolderSharing.hasCandidates(model.snapshot, for: id) ? "Done" : "Continue", isEnabled: !pairing.isSaving) { self.advance() },
                         leading: model.snapshot.server(id)?.isConnected == true ? nil
                             : .init(title: pairing.isNew ? "Change Server" : "Add Another Server", isEnabled: !model.isRunning(.server(id))) { Task { await self.pairing.startOver() } })
        }
    }

    private var details: SetupActions.Action {
        .init(title: pairing.isShowingLog ? "Hide Details" : "Show Details") { self.pairing.isShowingLog.toggle() }
    }

    private var folderActions: SetupActions {
        if let sharing { return sharingActions(sharing) }
        // With a server at hand there is nothing to go back to: the folder is all this window is about.
        let back = isSingleStep ? leave : SetupActions.Action(title: "Back") { self.goBack() }
        let later = isSingleStep ? nil : leave
        if choice.isAdding { return SetupActions(primary: .init(title: "Starting…", isEnabled: false) {}) }
        guard choice.path != nil else {
            return SetupActions(primary: .init(title: "Choose Folder…") { Task { await self.pickFolder() } }, leading: back, trailing: later)
        }
        // From an offer, the way back leads to the choice between offered folders and one's own.
        let list = SetupActions.Action(title: "Back") { self.choice.clear() }
        return SetupActions(primary: .init(title: "Start Syncing", isEnabled: choice.canAdd) { Task { await self.addFolder() } }, leading: choice.offer == nil ? back : list, trailing: later)
    }

    private func sharingActions(_ sharing: FolderSharing) -> SetupActions {
        if sharing.isWorking { return SetupActions(primary: .init(title: "Sharing…", isEnabled: false) {}) }
        let count = sharing.waiting.count
        guard count > 0 else { return SetupActions(primary: .init(title: "Done") { self.advance() }) }
        return SetupActions(primary: .init(title: count == 1 ? "Share 1 Folder" : "Share \(count) Folders") { Task { await self.shareFolders() } },
                            // Some may have been shared before one failed, and their password has to be kept.
                            leading: .init(title: "Skip") { sharing.hasEncrypted ? self.advance() : self.close() })
    }

    func pickFolder() async {
        let message = choice.offer.map { String(localized: "Choose where “\($0.name)” should go on this Mac.") } ?? String(localized: "Choose a folder on this Mac to keep in sync.")
        if let url = await FolderPicker.choose(message: message, startingAt: choice.path) { choice.choose(url) }
    }
}
