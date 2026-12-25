import ServerSetup
import SwiftUI

/// Where to sign in, where the server should keep its copies, and whose machine it is.
struct SSHFields: View {
    @Bindable var pairing: ServerPairing

    @FocusState private var isDestinationFocused: Bool

    var body: some View {
        LabeledContent("Server") {
            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    TextField("Server", text: $pairing.destination, prompt: Text(ServerPairing.placeholder))
                        .labelsHidden()
                        .autocorrectionDisabled()
                        .focused($isDestinationFocused)
                    if !pairing.hosts.isEmpty { hostMenu }
                }
                Text("Port").foregroundStyle(.secondary)
                TextField("Port", text: $pairing.port, prompt: Text("22")).labelsHidden().monospacedDigit().frame(width: 58)
            }
        }
        if !pairing.isDestinationValid { FieldNote(Text("Enter a name or address, like sam@203.0.113.5"), isWarning: true) }
        if !pairing.isPortValid { FieldNote(Text("The port is a number between 1 and 65535"), isWarning: true) }
        TextField("Keep folders in", text: $pairing.directory, prompt: Text(ServerPairing.defaultDirectory)).autocorrectionDisabled()
        OwnershipFields(isUntrusted: $pairing.isUntrusted)
            .onAppear { isDestinationFocused = true }
    }

    /// Hosts from the user's ssh configuration.
    private var hostMenu: some View {
        Menu {
            ForEach(pairing.hosts) { host in
                Button {
                    pairing.destination = host.alias
                } label: {
                    Text(host.alias)
                    if let detail = detail(of: host) { Text(detail) }
                }
            }
        } label: {
            Label("Servers from your SSH configuration", systemImage: "chevron.up.chevron.down").labelStyle(.iconOnly)
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Servers from your SSH configuration")
    }

    private func detail(of host: SSHHost) -> String? {
        guard let name = host.hostName else { return host.user }
        return host.user.map { "\($0)@\(name)" } ?? name
    }
}
