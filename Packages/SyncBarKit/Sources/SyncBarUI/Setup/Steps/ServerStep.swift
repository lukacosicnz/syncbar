import SwiftUI
import SyncCore
import SyncthingKit

/// Connects the server: a form, then the setup as it happens, then the state of the connection.
struct ServerStep: View {
    var flow: SetupFlow

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .top) {
            switch flow.pairing.phase {
            case .form: ServerForm(pairing: flow.pairing, snapshot: flow.model.snapshot, isAdditional: flow.isSingleStep).transition(change)
            case .settingUp, .failed: ServerSetupView(pairing: flow.pairing).transition(change)
            case .added(let id): ServerLinkView(id: id, name: flow.pairing.workingName, warnings: flow.pairing.progress.warnings, model: flow.model).transition(change)
            }
        }
        .animation(.smooth(duration: 0.35), value: stage)
    }

    private var change: AnyTransition { reduceMotion ? .opacity : AnyTransition(.blurReplace) }

    /// A failure belongs to the same view as the setup it ended.
    private var stage: Int {
        switch flow.pairing.phase {
        case .form: 0
        case .settingUp, .failed: 1
        case .added: 2
        }
    }
}

private struct ServerForm: View {
    @Bindable var pairing: ServerPairing
    var snapshot: SyncSnapshot
    /// There are servers and folders already; this is one more.
    var isAdditional: Bool

    var body: some View {
        VStack(spacing: 10) {
            StepHeader(title: isAdditional ? Text("Add a server") : Text("Connect your server"), message: message, isCompact: true)
            Picker("How to connect", selection: $pairing.method) {
                Text("Set Up over SSH").tag(ServerPairing.Method.ssh)
                Text("Already Runs Syncthing").tag(ServerPairing.Method.manual)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if !snapshot.engine.isRunning {
                Notice(kind: .warning, title: snapshot.headline, message: snapshot.detail()).frame(width: SetupMetrics.contentWidth)
            }
            StepForm {
                switch pairing.method {
                case .ssh: SSHFields(pairing: pairing)
                case .manual: ManualServerFields(pairing: pairing, thisDevice: snapshot.thisDevice)
                }
            }
        }
        .task { await pairing.loadHosts() }
    }

    private var message: Text {
        switch pairing.method {
        case .ssh: Text("SyncBar signs in, installs Syncthing for that user, starts it with the server and makes it trust this Mac.")
        case .manual: Text("Enter the server’s ID here and this Mac’s ID on the server.")
        }
    }
}

/// Decides whether the server gets readable files. Asked once, while nothing is there yet: a readable copy
/// doesn't become encrypted later.
struct OwnershipFields: View {
    @Binding var isUntrusted: Bool

    var body: some View {
        Picker("This server", selection: $isUntrusted) {
            Text("It’s mine: files are stored normally").tag(false)
            Text("It’s rented or shared: only store encrypted copies").tag(true)
        }
        .pickerStyle(.radioGroup)
        if isUntrusted {
            FieldNote(Text("The server can’t read your files or their names. It still sees the folder’s own name, roughly how much there is, and when something changes. Syncthing calls this feature beta."))
                .padding(.leading, 20)
        }
    }
}
