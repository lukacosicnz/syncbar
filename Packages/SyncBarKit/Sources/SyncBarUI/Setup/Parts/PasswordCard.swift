import SwiftUI

/// Passwords of folders that were just encrypted for an untrusted server. Shown once, while the person is
/// here anyway and can put them somewhere safe.
struct PasswordCard: View {
    struct Entry: Identifiable, Equatable {
        var id: String
        var folders: [String]
        var password: String
    }

    var entries: [Entry]

    var body: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "key.fill").font(.title3).foregroundStyle(Palette.server).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entries.count == 1 ? "Keep this password" : "Keep these passwords").font(.headline)
                        (entries.count == 1 ? Text("Without it nobody, including you, can read what’s encrypted. A password manager is a good place for it.")
                            : Text("Without them nobody, including you, can read what’s encrypted. A password manager is a good place for them."))
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                ForEach(entries) { entry in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            if entries.count > 1 { Text(entry.folders.summary()).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle) }
                            Text(entry.password).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                                .accessibilityLabel("Password for \(entry.folders.summary())").accessibilityValue(entry.password)
                        }
                        Spacer(minLength: 0)
                        CopyButton(text: entry.password, isSecret: true).controlSize(.small)
                    }
                    .padding(.leading, 30)
                }
            }
        }
        .frame(width: SetupMetrics.contentWidth)
    }
}
