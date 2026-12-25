import SwiftUI
import SyncCore

/// How this Mac finds a server: by itself, at fixed addresses, or both.
struct AddressSection: View {
    var server: Server
    @Binding var addresses: [String]
    @State private var newAddress = ""
    @State private var error: String?
    @FocusState private var isAdding: Bool

    var body: some View {
        let list = ServerAddressList(urls: addresses)
        Section {
            Toggle(isOn: Binding { list.isAutomatic } set: { isOn in change { $0.isAutomatic = isOn } }) {
                Text("Find automatically")
                Text(list.addresses.isEmpty ? "Add an address before turning this off." : "Looks on your network and asks Syncthing’s discovery servers.")
            }
            .disabled(list.addresses.isEmpty && list.isAutomatic)

            ForEach(list.addresses) { address in
                AddressRow(address: address, replace: { new in replace(address, with: new) }, remove: { change { $0.addresses.removeAll { $0 == address } } })
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    TextField("New address", text: $newAddress, prompt: Text("Name or IP address, such as nas.example.com"))
                        .labelsHidden()
                        .multilineTextAlignment(.leading)
                        .autocorrectionDisabled()
                        .focused($isAdding)
                        .onSubmit(add)
                    Button("Add", action: add).disabled(newAddress.allSatisfy(\.isWhitespace))
                }
                if let error { InputError(error) }
            }
            .onChange(of: newAddress) { error = nil }
        } header: {
            Text("Addresses")
        } footer: {
            Text("Port \(String(ServerAddress.defaultPort)) is used unless you add another one, as in nas.example.com:22001.")
        }
    }

    private func change(_ edit: (inout ServerAddressList) throws -> Void) rethrows {
        var list = ServerAddressList(urls: addresses)
        try edit(&list)
        addresses = list.urls
    }

    private func replace(_ old: ServerAddress, with new: ServerAddress) {
        change { list in
            guard let index = list.addresses.firstIndex(of: old) else { return }
            list.addresses.remove(at: index)
            var rest = list
            rest.add(new)
            // Stays in its place unless it became the same as another one.
            if rest.addresses.count > list.addresses.count { list.addresses.insert(new, at: index) } else { list = rest }
        }
    }

    private func add() {
        do {
            try change { try $0.add(parsing: newAddress) }
            newAddress = ""
            isAdding = true
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct AddressRow: View {
    var address: ServerAddress
    var replace: (ServerAddress) -> Void
    var remove: () -> Void
    @State private var error: String?
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                CommitField("Address", value: address.text, revert: { error = nil }, commit: edit)
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .autocorrectionDisabled()
                if case .host(let host, let port, let transport) = address {
                    Picker("Protocol", selection: Binding { transport } set: { replace(.host(host, port: port, $0)) }) {
                        Text("TCP and QUIC").tag(ServerAddress.Transport.any)
                        Text("TCP only").tag(ServerAddress.Transport.tcp)
                        Text("QUIC only").tag(ServerAddress.Transport.quic)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Button("Remove \(address.text)", systemImage: "minus.circle.fill", action: remove)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(isEnabled ? .secondary : .quaternary)
                    .help("Remove this address")
            }
            if let error { InputError(error) }
        }
    }

    private func edit(_ text: String) {
        do {
            var new = try ServerAddress(parsing: text)
            // Typed without a scheme: the protocol chosen next to the field still counts.
            if case .host(let host, let port, .any) = new, case .host(_, _, let transport) = address, !text.contains("://") { new = .host(host, port: port, transport) }
            error = nil
            if new != address { replace(new) }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Says what is wrong with something typed, right below it.
struct InputError: View {
    var message: String
    init(_ message: String) { self.message = message }

    var body: some View {
        Label { Text(verbatim: message) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.caution) }
            .font(.subheadline)
            .fixedSize(horizontal: false, vertical: true)
    }
}
