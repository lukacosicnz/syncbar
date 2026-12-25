import ServerSetup
import SwiftUI

/// The setup over SSH as it happens: a checklist that fills in, warnings, and the raw log for the curious.
struct ServerSetupView: View {
    var pairing: ServerPairing

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 14) {
            header
            ScrollView {
                VStack(spacing: 10) {
                    if case .failed(let failure) = pairing.phase { Notice(failure) }
                    if pairing.isShowingLog {
                        SetupLog(lines: pairing.progress.log).transition(.opacity)
                    } else {
                        checklist.transition(.opacity)
                        ForEach(pairing.progress.warnings, id: \.self) { Notice(kind: .warning, title: $0) }
                    }
                }
                .frame(width: SetupMetrics.contentWidth)
                .frame(maxWidth: .infinity)
                .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: pairing.progress.warnings)
                .animation(.smooth(duration: 0.25), value: pairing.isShowingLog)
            }
            .scrollBounceBehavior(.basedOnSize)
            .fadesWhereItContinues()
        }
    }

    private var checklist: some View {
        Card(padding: 0) {
            VStack(spacing: 0) {
                ForEach(ServerSetupStep.allCases, id: \.self) { step in
                    ChecklistRow(step: step, state: pairing.progress.state(of: step))
                    if step != ServerSetupStep.allCases.last { Divider().padding(.leading, 40) }
                }
            }
        }
    }

    private var header: StepHeader {
        if case .failed = pairing.phase {
            // With a result, the server is fine and only this Mac's part is missing.
            return StepHeader(title: pairing.result == nil ? Text("\(pairing.workingName) isn’t set up yet") : Text("\(pairing.workingName) isn’t ready yet"))
        }
        return StepHeader(title: Text("Setting up \(pairing.workingName)…"))
    }
}

private struct ChecklistRow: View {
    var step: ServerSetupStep
    var state: ServerSetupProgress.State

    var body: some View {
        HStack(spacing: 10) {
            indicator.frame(width: 18, height: 18)
            Text(title).foregroundStyle(state == .waiting ? .secondary : .primary)
            Spacer()
            if case .done(let detail?) = state { Text(detail).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).transition(.opacity) }
        }
        .padding(.horizontal, 12)
        .frame(height: 31)
        .animation(.smooth(duration: 0.25), value: state)
        .accessibilityElement(children: .combine)
        .accessibilityValue(spokenState)
    }

    @ViewBuilder private var indicator: some View {
        switch state {
        case .waiting: Image(systemName: "circle").foregroundStyle(.tertiary)
        case .running: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.good).transition(.scale(scale: 0.6).combined(with: .opacity))
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(Palette.critical)
        }
    }

    private var title: LocalizedStringKey {
        switch step {
        case .connect: "Sign in"
        case .install: "Install Syncthing"
        case .configure: "Configure Syncthing"
        case .start: "Start Syncthing"
        case .pair: "Pair with this Mac"
        }
    }

    private var spokenState: LocalizedStringKey {
        switch state {
        case .waiting: "Waiting"
        case .running: "In progress"
        case .done: "Done"
        case .failed: "Failed"
        }
    }
}

private struct SetupLog: View {
    var lines: [String]

    var body: some View {
        let text = lines.joined(separator: "\n")
        ScrollView {
            Text(text.isEmpty ? String(localized: "Nothing yet") : text)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
        }
        .defaultScrollAnchor(.bottom)
        .frame(height: 200)
        .background(.primary.opacity(0.055), in: .rect(cornerRadius: Metrics.cardRadius, style: .continuous))
        .overlay(alignment: .topTrailing) {
            CopyButton(text: text).labelStyle(.iconOnly).buttonStyle(.borderless).padding(8).opacity(text.isEmpty ? 0 : 1)
        }
    }
}
