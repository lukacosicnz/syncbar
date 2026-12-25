import AppKit
import SwiftUI
import SyncCore

/// Marks a server that only gets encrypted copies.
struct EncryptedMark: View {
    var body: some View {
        Image(systemName: "lock.fill")
            .imageScale(.small)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Only stores encrypted copies")
            .help("Only stores encrypted copies")
    }
}

/// The password of a folder's encrypted copies, hidden until someone asks for it.
struct PasswordValue: View {
    var password: String
    @State private var isShown = false
    @State private var didCopy = false

    var body: some View {
        HStack(spacing: 8) {
            if isShown {
                Text(verbatim: password)
                    .font(.system(size: 11.5, design: .monospaced))
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            } else {
                Text(verbatim: "••••••••••").accessibilityLabel("Hidden")
            }
            Button(isShown ? "Hide" : "Show") { isShown.toggle() }
            Button(didCopy ? "Copied" : "Copy") {
                SecretPasteboard.copy(password)
                didCopy = true
            }
        }
        .task(id: didCopy) {
            guard didCopy else { return }
            try? await Task.sleep(for: .seconds(1.6))
            didCopy = false
        }
    }
}

/// Readable while typing: with a typo, a new copy couldn't be opened again and an existing one not at all.
struct PasswordField: View {
    @Binding var password: String
    var prompt: LocalizedStringKey

    var body: some View {
        TextField("Password", text: $password, prompt: Text(prompt))
            .labelsHidden()
            .font(password.isEmpty ? .body : .body.monospaced())
            .autocorrectionDisabled()
    }
}

/// Which password a folder's first encrypted copy gets. Nobody has to come up with one.
struct NewPasswordRow: View {
    /// `nil` lets SyncBar make a strong one.
    @Binding var password: String?
    var explanation: LocalizedStringKey

    private static let safeLength = 12

    /// A short password is refused rather than just frowned upon, because it can't be changed later.
    static func isAcceptable(_ password: String?) -> Bool {
        password.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).count >= safeLength } ?? true
    }

    var body: some View {
        if password != nil {
            VStack(alignment: .leading, spacing: 5) {
                LabeledContent {
                    HStack(spacing: 8) {
                        PasswordField(password: Binding { password ?? "" } set: { password = $0 }, prompt: "At least \(Self.safeLength) characters")
                        Button("Use Automatic") { password = nil }
                    }
                } label: {
                    Text("Password")
                    Text("It can’t be changed later.")
                }
                if !Self.isAcceptable(password), password?.isEmpty == false {
                    InputError(String(localized: "Short passwords can be guessed. Use at least \(Self.safeLength) characters."))
                }
            }
        } else {
            LabeledContent {
                Button("Use My Own…") { password = "" }
            } label: {
                Text("Password")
                Text(explanation)
            }
        }
    }
}

enum SecretPasteboard {
    /// Marked the way clipboard managers recognise, so that a password doesn't end up in their history. It also stays
    /// on this Mac instead of going to other devices.
    static func copy(_ secret: String) {
        let item = NSPasteboardItem()
        item.setString(secret, forType: .string)
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        NSPasteboard.general.prepareForNewContents(with: .currentHostOnly)
        NSPasteboard.general.writeObjects([item])
    }
}

extension AppModel {
    private struct PasswordUnknown: LocalizedError {
        var folder: String
        var errorDescription: String? { String(localized: "SyncBar doesn’t know the password of “\(folder)”.") }
    }

    /// Copies the passwords of these folders' encrypted copies.
    /// - Returns: whether it worked. If not, whatever would make them hard to find again shouldn't go ahead.
    func copyPasswords(of folders: [Folder]) async -> Bool {
        await perform(.other("copy-passwords"), failureTitle: folders.count == 1 ? "Couldn’t copy the password" : "Couldn’t copy the passwords") { service in
            var passwords: [(folder: String, password: String)] = []
            for folder in folders {
                guard let password = try await service.encryptionPassword(folder.id) else { throw PasswordUnknown(folder: folder.name) }
                passwords.append((folder.name, password))
            }
            let isSame = Set(passwords.map(\.password)).count == 1
            let text = isSame ? passwords[0].password : passwords.map { "\($0.folder): \($0.password)" }.joined(separator: "\n")
            await MainActor.run { SecretPasteboard.copy(text) }
        }
    }
}

extension [String] {
    /// "Documents, Projects, and 3 more": stays readable however many there are.
    func summary(limit: Int = 3) -> String {
        guard count > limit else { return formatted(.list(type: .and)) }
        let rest = count - limit + 1
        return (prefix(limit - 1) + [String(localized: "\(rest) more")]).formatted(.list(type: .and))
    }
}
