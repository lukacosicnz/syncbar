import SwiftUI
import SyncCore

/// Limits the lists to one folder. The folder's name is also in the title bar, so the state doesn't depend on
/// noticing a filled symbol.
struct FolderFilterMenu: View {
    @Binding var folderID: String?
    var folders: [Folder]

    var body: some View {
        Menu {
            Picker("Folder", selection: $folderID) {
                Text("All Folders").tag(String?.none)
                Divider()
                ForEach(folders) { folder in Text(folder.name).tag(Optional(folder.id)) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label {
                Text("Folder")
            } icon: {
                Image(systemName: folderID == nil ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill").accessibilityLabel(spokenName)
            }
        }
        // Toolbar menus in the default style don't exist for VoiceOver once their arrow is hidden. In this one
        // they do, under the name of their symbol, and they look the same at the size of the other buttons.
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 36)
        .help("Show only one folder")
        .disabled(folders.isEmpty)
    }

    private var spokenName: Text {
        folders.first { $0.id == folderID }.map { Text("Folder: \($0.name)") } ?? Text("Folder: all")
    }
}
