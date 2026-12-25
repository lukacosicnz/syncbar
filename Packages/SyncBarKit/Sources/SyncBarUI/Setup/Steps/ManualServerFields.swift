import SwiftUI
import SyncCore
import SyncthingKit

/// For servers that already run Syncthing: exchange device IDs.
struct ManualServerFields: View {
    @Bindable var pairing: ServerPairing
    var thisDevice: ThisDevice?

    @State private var isShowingCode = false
    @FocusState private var isIDFocused: Bool

    var body: some View {
        if let failure = pairing.formFailure { LabeledContent("") { Notice(failure) } }
        LabeledContent("Device ID") {
            TextField("Device ID", text: $pairing.deviceIDText, prompt: Text("On the server, under Actions › Show ID"), axis: .vertical)
                .labelsHidden()
                .font(pairing.deviceIDText.isEmpty ? .body : .callout.monospaced())
                .lineLimit(1...2)
                .autocorrectionDisabled()
                .focused($isIDFocused)
                .onAppear { isIDFocused = true }
                // An ID takes a line and a half, so the corner is free.
                .overlay(alignment: .bottomTrailing) { if case .valid = pairing.idCheck { validMark } }
        }
        if case .invalid(let reason) = pairing.idCheck { FieldNote(Text(reason), isWarning: true) }
        TextField("Address", text: $pairing.address, prompt: Text("Optional, found automatically")).autocorrectionDisabled()
        if pairing.addresses == nil { FieldNote(Text("Enter a host name or IP address, like 203.0.113.5"), isWarning: true) }
        TextField("Name", text: $pairing.name, prompt: Text("Optional, the server’s own name"))
        OwnershipFields(isUntrusted: $pairing.isUntrusted)
        LabeledContent("This Mac’s ID") {
            if let thisDevice {
                HStack(spacing: 8) {
                    Text(thisDevice.id.rawValue).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    CopyButton(text: thisDevice.id.rawValue)
                    Button("QR Code", systemImage: "qrcode") { isShowingCode = true }
                        .labelStyle(.iconOnly)
                        .help("Show as a QR code")
                        .popover(isPresented: $isShowingCode) { QRCode(text: thisDevice.id.rawValue, size: 180).padding(16) }
                }
                .controlSize(.small)
            } else {
                Text("Available once Syncthing runs").foregroundStyle(.secondary)
            }
        }
    }

    private var validMark: some View {
        Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.good).padding(6).accessibilityLabel("This is a valid ID").transition(.opacity)
    }
}
