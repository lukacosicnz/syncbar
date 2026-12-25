import AppKit
import SwiftUI
import SyncCore

/// Everything that wants a decision: a failed action, a daemon that can't run, problems, and requests.
struct PanelNotices: View {
    @Environment(AppModel.self) private var model
    /// Not there in pictures.
    @Environment(PanelPresentation.self) private var presentation: PanelPresentation?
    /// More than this would bury the rest. The others are one click away.
    private static let limit = 3
    @State private var showsAll = false

    var body: some View {
        let snapshot = model.snapshot
        if let failure = model.failure {
            PanelNotice(symbol: "xmark.circle.fill", tone: .critical, title: failure.title, message: failure.message, dismiss: { model.failure = nil }) {}
        }
        switch snapshot.status {
        case .setUp(let step): SetupNotice(step: step)
        case .engineFailed(let failure): EngineNotice(failure: failure)
        case .stopped where snapshot.engine.canStartAndStop:
            PanelNotice(symbol: "stop.circle.fill", tone: .neutral, title: "Nothing is being synced", message: "Syncthing is stopped, on this Mac only. It also stays off after a restart, until you start it again.") {}
        default: EmptyView()
        }
        // Things that are merely good to know stay next to the server or folder they are about.
        let problems = snapshot.importantProblems
        ForEach(showsAll ? problems : Array(problems.prefix(Self.limit))) { problem in
            PanelNotice(symbol: problem.severity == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill", tone: problem.severity == .critical ? .critical : .caution,
                   title: problem.title, message: problem.message) { ProblemActions(problem: problem) }
        }
        if problems.count > Self.limit {
            Button(showsAll ? "Show Less" : "Show \(problems.count - Self.limit) More") { withAnimation(.smooth(duration: 0.3)) { showsAll.toggle() } }
                .buttonStyle(.link).font(.subheadline)
                .onChange(of: presentation?.isShown) { showsAll = false }
        }
        ForEach(snapshot.requests) { RequestNotice(request: $0) }
    }
}

struct PanelNotice<Actions: View>: View {
    var symbol: String
    var tone: StatusTone
    var title: String
    var message: String
    var dismiss: (() -> Void)?
    @ViewBuilder var actions: Actions

    var body: some View {
        Card(tint: tone == .neutral ? nil : tone.color) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: symbol).foregroundStyle(tone == .neutral ? AnyShapeStyle(.secondary) : AnyShapeStyle(tone.color)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).fontWeight(.semibold)
                        if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
                    actions.controlSize(.small).buttonBorderShape(.capsule)
                }
                .font(.subheadline)
                Spacer(minLength: 0)
                if let dismiss { IconButton("Dismiss", systemImage: "xmark", action: dismiss) }
            }
        }
    }
}

/// The one thing to do next. Drawn by hand because system buttons lose their colour while another app is
/// active, which is always the case when this panel is open.
private struct WideButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .fontWeight(.semibold).foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(Color.accentColor.opacity(configuration.isPressed ? 0.8 : 1), in: .capsule)
            .contentShape(.capsule)
    }
}

private struct SetupNotice: View {
    var step: OverallStatus.SetupStep
    @Environment(WindowRouter.self) private var router

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                Text(message).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button(title) { router.openSetup(target) }.buttonStyle(WideButtonStyle())
            }
        }
    }

    private var title: LocalizedStringKey {
        switch step {
        case .engine: "Set Up…"
        case .server: "Add a Server…"
        case .folder: "Add a Folder…"
        }
    }
    private var target: SetupStep {
        switch step {
        case .engine: .engine
        case .server: .server
        case .folder: .folder
        }
    }
    private var message: LocalizedStringKey {
        switch step {
        case .engine: "Syncthing does the syncing. It runs by itself in the background, whether or not SyncBar is open."
        case .server: "Syncthing is running. Connect a server you can log in to, or any device that already runs Syncthing."
        case .folder: "Your server is set up. Folders you add are kept the same on both sides."
        }
    }
}

/// What helps when Syncthing can't start or doesn't answer.
private struct EngineNotice: View {
    var failure: EngineFailure
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router

    var body: some View {
        PanelNotice(symbol: "exclamationmark.octagon.fill", tone: .critical, title: title, message: message) {
            HStack(spacing: 8) { buttons }.disabled(model.isRunning(.engine))
        }
    }

    @ViewBuilder private var buttons: some View {
        switch failure {
        case .blockedInSystemSettings:
            Button("Open Login Items…") { LoginItem.shared.openSystemSettings() }
            tryAgain
        case .portInUse:
            if isOurs { Button("Use Another Port") { Task { await model.perform(.engine, failureTitle: "Couldn’t change the port") { try await $0.moveEngineToFreePort() } } } }
            tryAgain
        case .notResponding:
            if model.snapshot.engine.canStartAndStop { Button("Restart Syncthing") { Task { await model.restartEngine() } } }
            log
        case .accessDenied, .unreachable, .notSyncthing:
            if isOwn {
                Button("Check Connection…") { router.openSettings(.syncthing) }
            } else {
                tryAgain
                log
            }
        case .configurationInvalid:
            if let home = model.snapshot.engine.home { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([home.appending(path: "config.xml")]) } }
            log
        case .binaryDamaged where isOurs:
            Button("Reinstall…") { router.openSetup(.engine) }
        case .configurationTooNew where isOurs:
            Button("Update…") { router.openSetup(.engine) }
        case .binaryDamaged, .configurationTooNew, .lockedByAnotherInstance, .keepsCrashing, .other:
            tryAgain
            log
        }
    }
    /// Only the copy that SyncBar installed can be changed from here.
    private var isOurs: Bool { model.snapshot.engine.management == .standalone }
    /// Somebody has entered the address and the key.
    private var isOwn: Bool { model.settings.ownEngine != nil }
    private var tryAgain: some View { Button("Try Again") { Task { await model.startEngine() } } }
    private var log: some View { Button("Show Log") { router.openSettings(.syncthing, .log) } }

    private var title: String {
        switch failure {
        case .blockedInSystemSettings: "Turn Syncthing back on"
        case .portInUse(let port): "Port \(String(port)) is taken"
        case .lockedByAnotherInstance: "Syncthing is already running"
        case .configurationInvalid: "The configuration is damaged"
        case .configurationTooNew: "Syncthing is out of date"
        case .keepsCrashing: "Syncthing keeps quitting"
        case .binaryDamaged: "The program can’t be used"
        case .accessDenied: "Wrong API key"
        case .notResponding: "Syncthing is stuck"
        case .notSyncthing, .unreachable: "Wrong address?"
        case .other: "Something went wrong"
        }
    }
    private var message: String {
        switch failure {
        case .blockedInSystemSettings: "It’s switched off under Login Items & Extensions" + (isOurs ? ", where it’s listed as “Kastelo AB”, the company behind Syncthing." : ".")
        case .portInUse: "Syncthing needs a port for its web interface, and another program is using it." + (isOurs ? " SyncBar can pick a free one." : "")
        case .lockedByAnotherInstance: "Another copy is using the same settings. Quit it, then try again."
        case .configurationInvalid(let detail): "Syncthing can’t read config.xml (\(detail)). Older copies are in the same folder."
        case .configurationTooNew: "Its settings were saved by a newer version." + (isOurs ? "" : model.snapshot.engine.isFromHomebrew ? " Update it with “brew upgrade syncthing”." : " Update it, then try again.")
        case .keepsCrashing(let line): line.map { "Last message: \($0)" } ?? "It quits right after starting. The log may say why."
        case .binaryDamaged(let reason): reason
        case .accessDenied: isOwn ? "Syncthing refused SyncBar’s key. Copy the current one from its web interface." : "Syncthing refused SyncBar’s key. Another copy of it may be answering."
        case .notResponding: "It’s running but hasn’t answered for a minute."
        case .notSyncthing: "A program answers there, but it isn’t Syncthing."
        case .unreachable(let address): "Nothing answers at \(address)."
        case .other(let message): message
        }
    }
}

private struct RequestNotice: View {
    var request: IncomingRequest
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router

    var body: some View {
        PanelNotice(symbol: symbol, tone: .active, title: title, message: message) {
            HStack(spacing: 8) {
                switch request {
                case .device: Button("Connect") { respond("Couldn’t connect the device") { try await $0.accept(request, path: nil) } }
                case .folder: Button("Add…") { router.openSettings(.folders, .acceptFolder(request)) }
                }
                Button("Ignore") { respond("Couldn’t dismiss the request") { try await $0.dismiss(request) } }
            }
            .disabled(model.isRunning(.request(request.id)))
        }
    }

    private func respond(_ failureTitle: String, _ action: @escaping @Sendable (any SyncService) async throws -> Void) {
        Task { await model.perform(.request(request.id), failureTitle: failureTitle, action) }
    }

    private var symbol: String {
        switch request {
        case .device: "desktopcomputer"
        case .folder(_, _, _, _, let isEncrypted): isEncrypted ? "lock.fill" : "folder.fill"
        }
    }
    private var title: String {
        switch request {
        case .device(let id, let name, _): "“\(name.isEmpty ? id.short : name)” wants to connect"
        case .folder(let id, let label, _, let server, _): "\(server) offers “\(label.isEmpty ? id : label)”"
        }
    }
    private var message: String {
        switch request {
        case .device(let id, _, let address): "Only connect devices you know. Its ID starts with \(id.short)\(address.isEmpty ? "" : ", from \(address)")."
        case .folder(_, _, _, _, let isEncrypted): isEncrypted ? "It’s stored encrypted there. You need its password to read it." : "Choose where to keep it on this Mac."
        }
    }
}
