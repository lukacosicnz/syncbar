import ServerSetup
import SwiftUI
import SyncCore
import SyncthingKit

/// Introduces two servers to each other when SyncBar doesn't know how to log in to either.
struct ConnectServersSheet: View {
    var link: ServerLink

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// The server to log in to.
    @State private var host: DeviceID?
    @State private var addresses: [DeviceID: String] = [:]
    @State private var error: String?
    @State private var isConnecting = false
    @State private var showsSteps: Bool

    init(link: ServerLink, showsSteps: Bool = false) {
        self.link = link
        _showsSteps = State(initialValue: showsSteps)
    }

    var body: some View {
        let servers = [link.first, link.second].compactMap(model.snapshot.server)
        // One that may read the files has to do the encrypting for one that may not.
        let hosts = servers.contains { !$0.isUntrusted } ? servers.filter { !$0.isUntrusted } : servers
        VStack(spacing: 0) {
            if let host = hosts.first(where: { $0.id == host }) ?? hosts.first, let peer = servers.first(where: { $0.id != host.id }) {
                Form {
                    Section {
                        if hosts.count > 1 {
                            Picker("Log in to", selection: Binding { host.id } set: { self.host = $0 }) {
                                ForEach(hosts) { Text(verbatim: $0.name).tag($0.id) }
                            }
                        } else {
                            LabeledContent("Log in to", value: host.name)
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            TextField(text: address(of: host), prompt: Text(verbatim: "user@\(Self.exampleHost(host))")) {
                                Text("SSH address")
                                Text("What you type after “ssh” in Terminal.")
                            }
                            .autocorrectionDisabled()
                            .onSubmit { connect(host) }
                            if let error { InputError(error) }
                        }
                    } header: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Connect \(host.name) and \(peer.name)").font(.title3.weight(.semibold))
                            Text("SyncBar logs in to \(host.name) and introduces the two. From then on they sync with each other, even while this Mac sleeps.")
                                .font(.body).foregroundStyle(.secondary)
                        }
                        .padding(.bottom, 4)
                    }
                    Section("Connect them by hand", isExpanded: $showsSteps) { ConnectByHandSteps(host: host, peer: peer) }
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .fixedSize(horizontal: false, vertical: true)
                .disabled(isConnecting)
                .task(id: host.id) { await fillIn(host.id) }

                HStack {
                    if isConnecting { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Connect") { connect(host) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(isConnecting || (addresses[host.id] ?? "").allSatisfy(\.isWhitespace))
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
        }
        .frame(width: 520)
        // One of them was removed meanwhile, and there's nothing left to connect.
        .onChange(of: servers.count) { if servers.count < 2 { dismiss() } }
    }

    private func address(of host: Server) -> Binding<String> {
        Binding { addresses[host.id] ?? "" } set: { new in
            addresses[host.id] = new
            error = nil
        }
    }

    /// A login that was used before is most likely still the right one.
    private func fillIn(_ host: DeviceID) async {
        guard let known = await model.service.sshTarget(for: host), addresses[host]?.isEmpty != false else { return }
        addresses[host] = known.text
    }

    /// Where the server is reached for syncing is a good guess for where to log in.
    private static func exampleHost(_ server: Server) -> String {
        for address in ServerAddressList(urls: server.addresses).addresses { if case .host(let host, _, _) = address { return host } }
        return "example.com"
    }

    private func connect(_ host: Server) {
        guard let target = SSHTarget(parsing: addresses[host.id] ?? "") else {
            error = String(localized: "Enter it the way you log in from Terminal, such as user@example.com.")
            return
        }
        isConnecting = true
        Task {
            let isDone = await model.perform(.other("connect-\(link.id)"), failureTitle: "Couldn’t connect the servers") { [link, id = host.id] in try await $0.connectServers(link, targets: [id: target]) }
            isConnecting = false
            if isDone { dismiss() }
        }
    }
}

extension SSHTarget {
    /// The way it can be typed in again.
    var text: String {
        guard let port else { return destination }
        // "user@2001:db8::1:2222" would be ambiguous.
        return destination.contains(":") ? "-p \(port) \(destination)" : "\(destination):\(port)"
    }
}
