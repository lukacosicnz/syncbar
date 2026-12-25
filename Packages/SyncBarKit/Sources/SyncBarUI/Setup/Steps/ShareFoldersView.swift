import SwiftUI
import SyncCore

/// After adding another server: which of the folders that are already being synced it should get as well.
struct ShareFoldersView: View {
    @Bindable var sharing: FolderSharing

    private var isUntrusted: Bool { sharing.server?.isUntrusted ?? false }
    private var name: String { sharing.server?.name ?? String(localized: "the new server") }

    var body: some View {
        VStack(spacing: 14) {
            StepHeader(title: Text("What should \(name) keep?"), message: message, isCompact: true)
            if let failure = sharing.failure { Notice(failure).frame(width: SetupMetrics.contentWidth) }
            ScrollView {
                Card(padding: 0) {
                    VStack(spacing: 0) {
                        ForEach(sharing.candidates) { folder in
                            row(folder)
                            if folder.id != sharing.candidates.last?.id { Divider().padding(.leading, 40) }
                        }
                    }
                }
                .frame(width: SetupMetrics.contentWidth)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .fadesWhereItContinues()
        }
        .disabled(sharing.isWorking)
    }

    private var message: Text {
        isUntrusted ? Text("It gets an encrypted copy of each. Your other servers aren’t affected.")
            : Text("It gets a copy of each. Your other servers aren’t affected.")
    }

    private func row(_ folder: Folder) -> some View {
        Toggle(isOn: Binding { sharing.selection.contains(folder.id) } set: { isOn in
            if isOn { sharing.selection.insert(folder.id) } else { sharing.selection.remove(folder.id) }
        }) {
            HStack(spacing: 8) {
                FileIcon(name: folder.name, isDirectory: true, size: 22)
                Text(folder.name).lineLimit(1).truncationMode(.middle)
                Spacer()
                if isUntrusted { EncryptedLabel() }
                Text(Format.bytes(folder.totalBytes)).foregroundStyle(.secondary).monospacedDigit().frame(minWidth: 64, alignment: .trailing)
            }
        }
        .toggleStyle(.checkbox)
        .disabled(sharing.shared.contains(folder.id))
        .padding(.horizontal, 12)
        .frame(height: 40)
    }
}
