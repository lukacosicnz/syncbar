import AppKit
import SwiftUI
import SyncCore

/// The end: what is happening now, in the same words as the menu bar panel, and what is good to know.
struct DoneStep: View {
    var flow: SetupFlow

    @State private var login = LoginItem.shared
    @State private var passwords: [PasswordCard.Entry] = []

    private var snapshot: SyncSnapshot { flow.model.snapshot }

    var body: some View {
        VStack(spacing: 18) {
            StepHeader(title: Text(snapshot.headline).monospacedDigit(), message: Text(snapshot.detail()).monospacedDigit())
                .contentTransition(.numericText())
                .animation(.smooth(duration: 0.3), value: snapshot.headline)
            if !passwords.isEmpty { ScrollView { PasswordCard(entries: passwords).frame(maxWidth: .infinity) }.scrollBounceBehavior(.basedOnSize).fixedSize(horizontal: false, vertical: passwords.count < 4) }
            if !flow.isSingleStep { facts }
        }
        .onAppear { login.refresh() }
        .task(id: flow.newlyEncrypted.map(\.id)) { await loadPasswords() }
    }

    private var facts: some View {
        VStack(alignment: .leading, spacing: 14) {
            Fact(title: "Look for this icon in the menu bar", text: "Click it to see progress, pause, or change settings.") { MenuBarSample(glyph: MenuBarIcon.glyph(for: snapshot)) }
            Fact(symbol: "moon.zzz.fill", style: .secondary, title: "Files keep syncing when SyncBar is closed", text: "Syncthing runs on its own and starts when you log in.")
            Fact(symbol: "power", style: .secondary, title: "Open SyncBar at login") {
                Toggle("Open SyncBar at login", isOn: Binding { login.isEnabled } set: { login.set($0) }).toggleStyle(.switch).labelsHidden()
            }
            if login.needsApproval || login.errorMessage != nil {
                HStack {
                    Text(login.errorMessage ?? String(localized: "macOS wants you to allow this first.")).font(.callout).foregroundStyle(.secondary)
                    Button("Open Login Items…") { login.openSystemSettings() }.controlSize(.small)
                }
                .padding(.leading, 50)
            }
        }
        .frame(width: 420)
    }

    /// Usually it's the same one for all folders. A folder without one, or a service that can't tell, isn't listed.
    private func loadPasswords() async {
        var entries: [PasswordCard.Entry] = []
        for folder in flow.newlyEncrypted {
            guard let password = try? await flow.model.service.encryptionPassword(folder.id), !password.isEmpty else { continue }
            if let index = entries.firstIndex(where: { $0.password == password }) { entries[index].folders.append(folder.name) }
            else { entries.append(PasswordCard.Entry(id: folder.id, folders: [folder.name], password: password)) }
        }
        withAnimation(.smooth(duration: 0.3)) { passwords = entries }
    }
}

/// SyncBar's icon the way a pressed menu bar item looks, so it can be recognized up there.
private struct MenuBarSample: View {
    var glyph: MenuBarIcon.Glyph

    var body: some View {
        Image(nsImage: MenuBarIcon.image(glyph))
            .frame(width: 34, height: 24)
            .background(.primary.opacity(0.16), in: .capsule)
    }
}
