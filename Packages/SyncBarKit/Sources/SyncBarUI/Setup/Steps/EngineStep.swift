import EngineKit
import SwiftUI
import SyncCore

/// Gets Syncthing running on this Mac. Passed over when it already is.
struct EngineStep: View {
    var flow: SetupFlow

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 18) {
            header
            switch flow.engineStage {
            case .offer:
                InstallFacts(isUnderway: false)
            case .installing(let step):
                InstallProgress(step: step)
                InstallFacts(isUnderway: true)
            case .existing(let engine):
                ExistingEngineCard(engine: engine)
            case .failed(let failure):
                Notice(failure).frame(width: SetupMetrics.contentWidth)
            case .looking:
                ProgressView().controlSize(.small)
            case .starting:
                ProgressView().controlSize(.small)
                // This is when macOS comes forward with its questions.
                if flow.installation.hasInstalled { InstallFacts(isUnderway: true) }
            case .running:
                Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(Palette.good).accessibilityHidden(true)
            case .stopped, .broken:
                EmptyView()
            }
        }
        .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
        .animation(.smooth(duration: 0.3), value: flow.engineStage.kind)
        .task { await flow.installation.look() }
    }

    @ViewBuilder private var header: some View {
        switch flow.engineStage {
        case .looking: StepHeader(title: Text("Looking for Syncthing…"))
        case .offer(let keepsSettings):
            StepHeader(title: Text("Install Syncthing"), message: keepsSettings
                ? Text("An earlier Syncthing left its settings on this Mac. The new one takes them over, with the folders and servers in them.")
                : Text("Syncthing is a free, open-source tool that keeps folders in sync. It runs by itself in the background, even while SyncBar is closed."))
        case .existing:
            StepHeader(title: Text("Syncthing is already here"), message: Text("SyncBar can work with it. Folders and servers that are set up in it stay as they are."))
        case .installing: StepHeader(title: Text("Installing Syncthing…"))
        case .failed: StepHeader(title: flow.model.snapshot.engine.phase == .notInstalled ? Text("Syncthing couldn’t be installed") : Text("Syncthing couldn’t be started"))
        case .stopped: StepHeader(title: Text("Syncthing isn’t running"), message: Text("It’s installed on this Mac. Start it to continue."))
        case .starting: StepHeader(title: Text("Starting Syncthing…"))
        case .broken(let failure): StepHeader(title: Text(failure.headline), message: Text(failure.sentence))
        case .running: StepHeader(title: Text("Syncthing is running"), message: flow.model.snapshot.engine.version.map { Text("Version \($0.trimmingPrefix("v"))") })
        }
    }
}

/// Where Syncthing comes from, and what macOS is going to say about it.
private struct InstallFacts: View {
    /// The first fact is for deciding. After that, only what is about to appear on screen matters.
    var isUnderway: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if !isUnderway {
                Fact(symbol: "checkmark.seal", style: .secondary, text: "It comes from the Syncthing project. SyncBar checks the developer’s signature before installing it.")
            }
            Fact(symbol: "bell.badge", style: .secondary, text: "macOS will tell you about a new background item. It may be listed as “Kastelo AB”, the company that signs Syncthing.")
            Fact(symbol: "network", style: .secondary, text: "It also asks if “syncthing” may find devices on your local network. Allow it if your server is there too, at home or in the office. You can change it in System Settings › Privacy & Security › Local Network.")
        }
        .frame(width: SetupMetrics.formWidth)
    }
}

extension EngineStage {
    /// Tells states apart for animation, without the progress inside them.
    fileprivate var kind: Int {
        switch self {
        case .looking: 0
        case .offer: 1
        case .existing: 2
        case .installing: 3
        case .failed: 4
        case .stopped: 5
        case .starting: 6
        case .broken: 7
        case .running: 8
        }
    }
}

private struct InstallProgress: View {
    var step: InstallStep

    var body: some View {
        VStack(spacing: 8) {
            if case .downloading(let received, let total) = step, total > 0 {
                ProgressView(value: min(1, Double(received) / Double(total)))
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            label.font(.callout).foregroundStyle(.secondary).monospacedDigit().contentTransition(.numericText())
        }
        .frame(width: 340)
    }

    private var label: Text {
        switch step {
        case .lookingUpRelease: Text("Looking up the latest version")
        case .downloading(let received, let total): total > 0 ? Text("Downloading \(Format.bytes(received)) of \(Format.bytes(total))") : Text("Downloading")
        case .verifying: Text("Checking the signature")
        case .installing: Text("Installing")
        case .starting: Text("Starting for the first time")
        }
    }
}

/// The Syncthing that was found, and who looks after it.
private struct ExistingEngineCard: View {
    var engine: ExistingEngine

    var body: some View {
        Card(padding: 14) {
            HStack(spacing: 14) {
                Image(systemName: "shippingbox.fill").font(.title).foregroundStyle(Palette.mac).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(engine.version.map { "Syncthing \($0.trimmingPrefix("v"))" } ?? "Syncthing").font(.headline)
                    owner.foregroundStyle(.secondary)
                }
                Spacer()
                StatusLabel(text: engine.isRunning ? String(localized: "Running") : String(localized: "Not running"), tone: engine.isRunning ? .good : .neutral)
            }
        }
        .frame(width: 400)
        .accessibilityElement(children: .combine)
    }

    private var owner: Text {
        switch engine.manager {
        case .launchAgent(_, let name): Text("Looked after by \(name)")
        case .unknown: engine.isRunning ? Text("Started by another program") : Text("Set up here earlier")
        }
    }
}
