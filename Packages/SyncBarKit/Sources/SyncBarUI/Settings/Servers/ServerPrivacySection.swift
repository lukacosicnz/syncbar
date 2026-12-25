import SwiftUI
import SyncCore

/// Whether a server may read what it stores.
struct ServerPrivacySection: View {
    var server: Server
    var draft: LiveDraft<ServerDraft>
    @Environment(AppModel.self) private var model

    var body: some View {
        let isShared = model.snapshot.folders.contains { $0.sharedWith.contains(server.id) }
        Section {
            ExplainedToggle("Only store encrypted copies",
                            "The server can’t see what’s in your files, what they’re called or their dates. It can see the names of the synced folders, roughly how many files there are and how big they are, and when something changes.",
                            isOn: isUntrusted)
                .disabled(isShared)
        } header: {
            Text("Privacy")
        } footer: {
            if isShared {
                Text("To change this, stop syncing all folders with \(server.name) first. Copies that are already there stay the way they are.")
            } else if !isUntrusted.wrappedValue {
                Text("Made for a server that isn’t yours alone, such as a rented one. Syncthing still calls this feature beta, so keep another copy of files you can’t lose.")
            }
        }
    }

    private var isUntrusted: Binding<Bool> {
        Binding { draft.value.isUntrusted } set: { isOn in
            draft.change {
                $0.isUntrusted = isOn
                // Syncthing never accepts folders from such a server by itself.
                if isOn { $0.acceptsFoldersAutomatically = false }
            }
        }
    }
}
