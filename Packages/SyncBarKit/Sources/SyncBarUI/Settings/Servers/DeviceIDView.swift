import SwiftUI
import SyncCore
import SyncthingKit

/// A device ID to copy or scan. Wraps after the fourth group, so it reads as two even lines.
struct DeviceIDView: View {
    var id: DeviceID
    @State private var showsCode = false

    var body: some View {
        HStack(spacing: 10) {
            Text(verbatim: id.rawValue)
                .font(.system(size: 11.5, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 236, alignment: .leading)
                .accessibilityLabel("Device ID")
                .accessibilityValue(id.rawValue)
            CopyButton(title: "Copy Device ID", text: id.rawValue).help("Copy")
            Button("Show QR Code", systemImage: "qrcode") { showsCode = true }
                .help("Show as a QR code")
                .popover(isPresented: $showsCode, arrowEdge: .bottom) {
                    VStack(spacing: 10) {
                        QRCode(text: id.rawValue, size: 168)
                        Text("Scan it with Syncthing on a phone or tablet.").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .padding(16)
                }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
    }
}
