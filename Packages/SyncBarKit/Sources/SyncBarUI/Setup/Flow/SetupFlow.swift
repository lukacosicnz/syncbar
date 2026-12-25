import Observation
import SyncCore
import SyncthingKit

/// Where the assistant is and what it has done. One object for the whole window, so that the stage at the
/// top, the step in the middle and the buttons at the bottom can't disagree.
@Observable
final class SetupFlow {
    private(set) var step: SetupStep
    /// Opened for one thing while everything else is in place, from the settings for example. Shows only
    /// what belongs to that and closes afterwards.
    private(set) var isSingleStep: Bool
    let installation: EngineInstallation
    let pairing: ServerPairing
    let choice: FolderChoice
    /// Set while a new server is being offered the folders that are already there.
    private(set) var sharing: FolderSharing?
    var isShowingCommands = false

    @ObservationIgnored let model: AppModel
    @ObservationIgnored private let router: WindowRouter
    /// The window opened before it was known whether Syncthing is there.
    @ObservationIgnored private var isUndecided: Bool

    init(model: AppModel, router: WindowRouter, opening requested: SetupStep) {
        let snapshot = model.snapshot
        let isSingleStep = Self.isAddition(requested, to: snapshot, isSetUp: model.settings.hasFinishedSetup)
        let step = isSingleStep ? requested : Self.start(at: requested, snapshot)
        self.model = model
        self.router = router
        self.isSingleStep = isSingleStep
        self.step = step
        isUndecided = requested == .welcome && snapshot.engine.phase == .checking
        installation = EngineInstallation(model: model)
        pairing = ServerPairing(model: model, showing: isSingleStep ? nil : snapshot.servers.first?.id)
        choice = FolderChoice(model: model)
    }

    // MARK: Where to begin

    /// Whether everything but the requested step is in place.
    static func isAddition(_ step: SetupStep, to snapshot: SyncSnapshot, isSetUp: Bool) -> Bool {
        let isRunning = snapshot.engine.isRunning, hasServers = !snapshot.servers.isEmpty, hasFolders = !snapshot.folders.isEmpty
        return switch step {
        case .welcome, .done: false
        // Without Syncthing there is no telling what its configuration contains.
        case .engine: isSetUp
        case .server: isRunning && hasFolders
        case .folder: isRunning && hasServers && (hasFolders || isSetUp)
        }
    }

    /// The first step that hasn't been done, judged by what is there rather than by what was clicked: the
    /// window may have been closed halfway, days ago.
    private static func firstUnfinished(_ snapshot: SyncSnapshot) -> SetupStep {
        if !snapshot.engine.isRunning { return .engine }
        if snapshot.servers.isEmpty { return .server }
        return snapshot.folders.isEmpty ? .folder : .done
    }

    private static func start(at requested: SetupStep, _ snapshot: SyncSnapshot) -> SetupStep {
        let next = firstUnfinished(snapshot)
        switch requested {
        case .welcome: return hasBegun(snapshot) ? next : .welcome
        // A server that was added can be looked at again, for the state of its connection. Nothing else can.
        case .server where next == .folder: return .server
        case .server, .folder, .done, .engine: return next
        }
    }

    /// Only this assistant installs a Syncthing that SyncBar looks after, so finding one means that it was
    /// here before. Someone else's Syncthing says nothing, and gets the welcome.
    private static func hasBegun(_ snapshot: SyncSnapshot) -> Bool {
        guard snapshot.engine.management == .standalone else { return false }
        return switch snapshot.engine.phase {
        case .checking, .notInstalled: false
        default: true
        }
    }

    /// Whether an open window should start over with another request. Something that is under way isn't given up for
    /// it, and what has been filled in for the same step isn't either.
    func givesWay(to other: SetupFlow) -> Bool {
        let isWorking = installation.isRunning || pairing.phase == .settingUp || pairing.isSaving || choice.isAdding || sharing?.isWorking == true
        if isWorking { return false }
        // It is done with one server, and the next one is asked for.
        if case .added = pairing.phase, other.pairing.phase == .form { return true }
        return other.step != step || other.isSingleStep != isSingleStep
    }

    // MARK: Moving on

    func advance() {
        isUndecided = false
        switch step {
        case .welcome: step = Self.firstUnfinished(model.snapshot)
        case .engine:
            let next = Self.firstUnfinished(model.snapshot)
            if isSingleStep, next == .done { return close() }
            isSingleStep = false
            step = next
        case .server:
            if case .added(let id) = pairing.phase, FolderSharing.hasCandidates(model.snapshot, for: id) {
                sharing = FolderSharing(model: model, server: id)
                step = .folder
            } else if isSingleStep {
                close()
            } else {
                step = model.snapshot.folders.isEmpty ? .folder : .done
            }
        case .folder:
            // On its own, the last page is only there for passwords that have to be kept.
            if isSingleStep, !hasEncrypted { close() } else { step = .done }
        case .done: finish()
        }
    }

    func goBack() {
        switch step {
        case .engine: step = .welcome
        case .folder:
            sharing = nil
            step = .server
        case .welcome, .server, .done: break
        }
    }

    /// Follows Syncthing: a finished installation leads on to the next step by itself.
    func engineChanged() async {
        let phase = model.snapshot.engine.phase
        if isUndecided, phase != .checking {
            isUndecided = false
            if Self.hasBegun(model.snapshot) { step = Self.firstUnfinished(model.snapshot) }
        }
        guard step == .engine, phase == .running else { return }
        // Long enough to see that it worked.
        try? await Task.sleep(for: .milliseconds(900))
        guard !Task.isCancelled, step == .engine else { return }
        advance()
    }

    /// Closes without finishing. The window picks up at the same place next time.
    func close() {
        stopWorking()
        router.closeSetup()
    }

    /// Stops whatever is running. The next visit starts from what has really been done.
    func stopWorking() {
        installation.cancel()
        pairing.cancel()
    }

    func finish() {
        model.settings.hasFinishedSetup = true
        router.closeSetup()
    }

    func addFolder() async {
        if await choice.add() { advance() }
    }

    func shareFolders() async {
        guard let sharing, await sharing.share() else { return }
        advance()
    }

    /// Whether this window has just put a folder on an untrusted server. Goes by what was done, because the snapshot
    /// only shows the folder a moment later.
    var hasEncrypted: Bool { sharing?.hasEncrypted ?? choice.hasEncrypted }

    /// The folders that this was about, as soon as the snapshot has them. Their passwords are shown at the end: without
    /// them the copies there are worth nothing.
    var newlyEncrypted: [Folder] {
        model.snapshot.folders.filter { folder in
            guard !folder.encryptedFor.isEmpty else { return false }
            if let sharing { return sharing.shared.contains(folder.id) && folder.encryptedFor.contains(sharing.serverID) }
            return folder.path == choice.path && choice.offer == nil
        }
    }

    // MARK: The stage

    var usesLargeStage: Bool {
        switch step {
        case .welcome, .engine: true
        case .server, .folder: false
        case .done: !hasEncrypted
        }
    }

    var scene: StageScene {
        let snapshot = model.snapshot
        let name = snapshot.thisDevice?.name ?? ""
        return StageScene(
            remaining: remaining, current: step, progress: step == .engine ? installation.progress : 0, isBusy: isBusy, serverFill: serverFill,
            macName: name.isEmpty ? String(localized: "This Mac") : name, serverName: serverName, isServerLocked: isServerLocked,
            syncLevel: step == .done && snapshot.status == .syncing ? snapshot.transfer.progress : nil)
    }

    private var remaining: Set<SetupStep> {
        let snapshot = model.snapshot
        let isLinked = shownServer.map { $0.isConnected || $0.isPaused } ?? false
        var steps: Set<SetupStep> = []
        if !snapshot.engine.isRunning { steps.insert(.engine) }
        if isSingleStep, step == .engine { return steps }
        if !isLinked { steps.insert(.server) }
        if let sharing {
            if sharing.shared.isEmpty { steps.insert(.folder) }
        } else if step == .folder {
            if !choice.isSettled { steps.insert(.folder) }
        } else if step == .server, isSingleStep {
            // The folders that are already there are offered to the new server next.
            steps.insert(.folder)
        } else if snapshot.folders.isEmpty {
            steps.insert(.folder)
        }
        return steps
    }

    /// The server this window is about: the one just added, or else the one that is already there.
    private var shownServer: Server? {
        if case .added(let id) = pairing.phase { return model.snapshot.server(id) }
        if step == .server { return nil }
        let candidates = step == .folder ? choice.servers : model.snapshot.servers
        return candidates.first { $0.isConnected } ?? candidates.first
    }

    private var isServerLocked: Bool { shownServer?.isUntrusted ?? (step == .server && pairing.isUntrusted) }

    private var serverFill: Double {
        switch pairing.phase {
        case .added: 1
        // Never quite full before the server is really there.
        case .settingUp, .failed: max(0.06, pairing.progress.finishedShare * 0.94)
        case .form: shownServer == nil ? 0 : 1
        }
    }

    private var serverName: String {
        if let shownServer { return shownServer.name }
        if pairing.phase != .form, !pairing.workingName.isEmpty { return pairing.workingName }
        return isSingleStep ? String(localized: "New server") : String(localized: "Your server")
    }

    private var isBusy: Bool {
        switch step {
        case .welcome: return false
        case .engine: return installation.isRunning
        case .server:
            if pairing.phase == .settingUp { return true }
            guard case .added = pairing.phase else { return false }
            return shownServer.map { $0.link == .connecting } ?? true
        case .folder, .done: return choice.isAdding || sharing?.isWorking == true || shownServer?.link == .connecting
        }
    }
}
