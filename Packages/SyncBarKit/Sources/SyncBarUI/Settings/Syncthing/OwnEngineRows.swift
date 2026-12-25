import SwiftUI
import SyncCore

/// Connects to a Syncthing the person looks after themselves. The address and key only count once Connect is
/// pressed: half a key would just produce an error.
struct OwnEngineRows: View {
    @Environment(AppModel.self) private var model
    @State private var isEditing = false
    @State private var draft = AppSettings.OwnEngine()

    var body: some View {
        ExplainedToggle("Use my own Syncthing", "Connects to a copy you installed and look after yourself.", isOn: isOn)
            .onChange(of: model.settings.ownEngine, initial: true) { _, engine in if let engine { draft = engine } }
        if isOn.wrappedValue {
            TextField("Address", text: $draft.address, prompt: Text(verbatim: "http://127.0.0.1:8384")).autocorrectionDisabled()
            if draft.endpoint == nil {
                InputError("Enter an address such as http://127.0.0.1:8384.")
            } else if draft.endpoint?.isLoopback == false {
                InputError("SyncBar expects Syncthing on this Mac. With another computer, folders can’t be opened or checked here.")
            }
            SecureField(text: $draft.apiKey, prompt: Text("Required")) {
                Text("API key")
                Text("In Syncthing’s web interface under Actions › Settings › General.")
            }
            LabeledContent {
                Button("Connect", action: connect).disabled(!canConnect)
            } label: {
                connection
            }
        }
    }

    private var isOn: Binding<Bool> {
        Binding { isEditing || model.settings.ownEngine != nil } set: { isOn in
            isEditing = isOn
            if isOn { draft = model.settings.ownEngine ?? .init() } else { model.settings.ownEngine = nil }
        }
    }

    private var canConnect: Bool { draft.endpoint?.apiKey.isEmpty == false && draft != model.settings.ownEngine }

    /// The live result, once this address is in use.
    @ViewBuilder private var connection: some View {
        if draft == model.settings.ownEngine {
            switch model.snapshot.engine.phase {
            case .running: StatusLabel(text: "Connected\(model.snapshot.engine.version.map { " to version \(versionNumber($0))" } ?? "")", tone: .good)
            case .checking, .starting: StatusLabel(text: "Connecting…", tone: .active)
            case .failed(let failure): StatusLabel(text: failure.explanation, tone: .critical)
            case .stopped, .stopping, .notInstalled: StatusLabel(text: "Nothing answers at this address", tone: .critical)
            }
        } else {
            StatusLabel(text: "Not connected yet", tone: .neutral)
        }
    }

    private func connect() {
        model.settings.ownEngine = draft
        isEditing = false
    }
}
