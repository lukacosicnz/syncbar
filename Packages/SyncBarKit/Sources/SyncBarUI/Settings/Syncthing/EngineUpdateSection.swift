import SwiftUI
import SyncCore

struct EngineUpdateSection: View {
    @Environment(AppModel.self) private var model
    @Environment(EngineOptionsEditor.self) private var options

    var body: some View {
        let engine = model.snapshot.engine
        if engine.phase != .notInstalled {
            Section("Updates") {
                if engine.update == .managedElsewhere || engine.isFromHomebrew {
                    LabeledContent {} label: {
                        Text("Updated from outside SyncBar")
                        Text(engine.isFromHomebrew ? "Homebrew installs new versions with “brew upgrade syncthing”." : "New versions come from wherever this copy was installed.")
                    }
                } else {
                    if let draft = options.draft(model) {
                        ExplainedToggle("Update automatically", "Syncthing looks for a new version twice a day and restarts itself after installing one.", isOn: draft.binding(\.automaticUpdates))
                            .disabled(!model.canEditSyncing)
                    }
                    state(engine.update)
                }
            }
        }
    }

    @ViewBuilder private func state(_ update: EngineUpdate) -> some View {
        switch update {
        case .unknown:
            row("Not checked yet") { checkButton }
        case .upToDate(let checkedAt):
            LabeledContent { checkButton } label: {
                Text("Syncthing is up to date")
                AgoText(date: checkedAt, prefix: "Checked ")
            }
        case .available(let version):
            row("Version \(versionNumber(version)) is available", "Syncing pauses for a few seconds while it’s installed.") {
                Button("What’s New") { Links.open(Links.syncthingReleases) }
                Button("Install") { Task { await model.perform(.updating, failureTitle: "Couldn’t install the update") { try await $0.installEngineUpdate() } } }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isRunning(.updating) || !model.canEditSyncing)
            }
        case .installing(let version):
            row("Installing version \(versionNumber(version))…") { ProgressView().controlSize(.small) }
        case .managedElsewhere:
            EmptyView()
        }
    }

    private func row(_ title: LocalizedStringKey, _ explanation: LocalizedStringKey? = nil, @ViewBuilder content: () -> some View) -> some View {
        LabeledContent { HStack(spacing: 8, content: content) } label: {
            Text(title)
            if let explanation { Text(explanation) }
        }
    }

    @ViewBuilder private var checkButton: some View {
        HStack(spacing: 8) {
            if model.isRunning(.updating) { ProgressView().controlSize(.small) }
            Button("Check Now") { Task { await model.perform(.updating, failureTitle: "Couldn’t check for updates") { try await $0.checkForEngineUpdate() } } }
                .disabled(model.isRunning(.updating) || !model.canEditSyncing)
        }
    }
}
