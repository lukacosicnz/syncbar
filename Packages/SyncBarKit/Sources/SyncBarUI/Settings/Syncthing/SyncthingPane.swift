import SwiftUI
import SyncCore

/// The program that does the syncing: its state, updates, connections and everything technical.
struct SyncthingPane: View {
    @Environment(AppModel.self) private var model
    var body: some View { Sections(usesOwnEngine: model.settings.ownEngine != nil) }

    private struct Sections: View {
        /// The address and the key are near the top for those who need them. Decided when the pane opens, so that
        /// nothing moves away from under the pointer.
        @State private var usesOwnEngine: Bool
        init(usesOwnEngine: Bool) { _usesOwnEngine = State(initialValue: usesOwnEngine) }

        var body: some View {
            PaneForm {
                EngineSection()
                if usesOwnEngine { Section { OwnEngineRows() } }
                EngineUpdateSection()
                ConnectionMethodsSection()
                PrivacySection()
                EngineToolsSection()
                EngineAdvancedSection(offersOwnEngine: !usesOwnEngine)
            }
        }
    }
}

private struct EngineSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let engine = model.snapshot.engine
        let summary = EngineSummary(engine.phase)
        Section {
            HStack(spacing: 12) {
                IconTile(symbol: SettingsPane.syncthing.symbol, tint: SettingsPane.syncthing.tint, size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "Syncthing").font(.title2.weight(.semibold))
                    StatusLabel(text: summary.text, tone: summary.tone)
                }
                Spacer(minLength: 12)
                EngineButtons()
            }
            .padding(.vertical, 4)

            if case .failed(let failure) = engine.phase {
                NoticeRow(look: .symbol("exclamationmark.octagon.fill", .critical), title: Text(failure.headline), message: Text(failure.sentence)) {
                    EngineFailureActions(failure: failure)
                }
            }
            if model.snapshot.problems.contains(.restartNeeded) {
                NoticeRow(look: .symbol("arrow.clockwise.circle.fill", .caution), title: Text(Problem.restartNeeded.title), message: Text(Problem.restartNeeded.message)) {
                    ProblemActions(problem: .restartNeeded)
                }
            }
            if engine.phase == .notInstalled {
                Text("Syncthing is a free, open-source program that copies files directly between your devices, encrypted on the way.").foregroundStyle(.secondary)
            } else {
                if let version = engine.version { LabeledContent("Version", value: versionNumber(version)) }
                if let startedAt = engine.startedAt { LabeledContent("Running since") { Text(startedAt, format: .dateTime.month(.abbreviated).day().hour().minute()) } }
                if let memory = engine.memory { LabeledContent("Memory") { Text(verbatim: Format.bytes(memory)).monospacedDigit() } }
                LabeledContent {
                    Text(verbatim: engine.managerName)
                } label: {
                    Text("Managed by")
                    Text(engine.managerExplanation)
                }
            }
        }
    }
}

private struct EngineButtons: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router

    var body: some View {
        let engine = model.snapshot.engine
        HStack(spacing: 8) {
            switch engine.phase {
            case .notInstalled:
                Button("Set Up…") { router.openSetup(.engine) }.buttonStyle(.borderedProminent)
            case .running where engine.canStartAndStop:
                Button("Restart") { Task { await model.restartEngine() } }
                Button("Stop") { Task { await model.stopEngine() } }
            case .stopped where engine.canStartAndStop:
                Button("Start") { Task { await model.startEngine() } }.buttonStyle(.borderedProminent)
            case .checking, .starting, .stopping:
                ProgressView().controlSize(.small)
            default:
                EmptyView()
            }
        }
        .disabled(model.isRunning(.engine))
    }
}

private struct ConnectionMethodsSection: View {
    @Environment(AppModel.self) private var model
    @Environment(EngineOptionsEditor.self) private var options

    var body: some View {
        if let draft = options.draft(model) {
            Section {
                ExplainedToggle("Local discovery", "Finds servers on the same network. Turn it off to stop announcing this Mac there.", isOn: draft.binding(\.localDiscovery))
                ExplainedToggle("Global discovery", "Finds servers over the internet by asking Syncthing’s discovery servers. Not needed if every server has a fixed address.", isOn: draft.binding(\.globalDiscovery))
                ExplainedToggle("Relays", "Passes encrypted data through a public server when there’s no direct way. Slower, so turn it off if you’d rather wait for a direct connection.", isOn: draft.binding(\.relays))
                ExplainedToggle("Open a port on the router", "Lets servers connect to this Mac. Turn it off if you forward the port yourself.", isOn: draft.binding(\.natTraversal))
            } header: {
                Text("Ways to connect")
            }
            .disabled(!model.canEditSyncing)
        }
    }
}

private struct PrivacySection: View {
    @Environment(AppModel.self) private var model
    @Environment(EngineOptionsEditor.self) private var options

    var body: some View {
        if let draft = options.draft(model) {
            Section("Sent to the Syncthing project") {
                ExplainedToggle("Usage statistics", "Anonymous numbers once a day, such as how many folders there are and how big they are. No names.", isOn: draft.binding(\.usageReporting))
                ExplainedToggle("Crash reports", "Technical details when Syncthing crashes, so it can be fixed.", isOn: draft.binding(\.crashReporting))
            }
            .disabled(!model.canEditSyncing)
        }
    }
}

private struct EngineToolsSection: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router
    @Environment(SettingsNavigator.self) private var navigator

    var body: some View {
        if model.snapshot.engine.phase != .notInstalled {
            Section("Tools") {
                row("Folder access", "Lets Syncthing read protected places such as Documents and Desktop.") {
                    Button("Set Up…") { router.openAccessHelp() }
                }
                row("Web interface", "Syncthing’s own settings, for anything that isn’t here.") {
                    Button("Open") { Links.open(model.snapshot.engine.webInterface) }.disabled(!model.snapshot.engine.isRunning || model.snapshot.engine.webInterface == nil)
                }
                row("Log", "What Syncthing has been doing, for finding out why something doesn’t work.") {
                    Button("Show") { navigator.present(.log) }
                }
            }
        }
    }

    private func row(_ title: LocalizedStringKey, _ explanation: LocalizedStringKey, @ViewBuilder button: () -> some View) -> some View {
        LabeledContent(content: button) {
            Text(title)
            Text(explanation)
        }
    }
}
