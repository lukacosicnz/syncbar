import SwiftUI
import SyncCore

/// The right-hand side: the current pane or page with its title and the way back.
struct SettingsDetail: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigator.self) private var navigator
    @State private var hasSettled = false

    var body: some View {
        content
            // A new place starts at the top with fresh state.
            .id(navigator.place)
            .navigationTitle(hasSettled ? title : Text(verbatim: ""))
            .toolbar {
                ToolbarItemGroup(placement: .navigation) {
                    Button("Back", systemImage: "chevron.backward") { navigator.goBack() }
                        .keyboardShortcut("[")
                        .disabled(!navigator.canGoBack)
                        .help("Back")
                    Button("Forward", systemImage: "chevron.forward") { navigator.goForward() }
                        .keyboardShortcut("]")
                        .disabled(!navigator.canGoForward)
                        .help("Forward")
                }
            }
            // The app shell gives a new window its own title after SwiftUI has set this one, and SwiftUI only
            // sets it again when it changes. So it changes once, as soon as the window is up.
            .task { hasSettled = true }
    }

    @ViewBuilder private var content: some View {
        switch navigator.place.page {
        case .folder(let id): FolderPage(folderID: id)
        case .gitHandoff(let id): GitHandoffPage(folderID: id)
        case .server(let id): ServerPage(serverID: id)
        case nil:
            switch navigator.place.pane {
            case .general: GeneralPane()
            case .folders: FoldersPane()
            case .servers: ServersPane()
            case .speed: SpeedPane()
            case .notifications: NotificationsPane()
            case .syncthing: SyncthingPane()
            case .about: AboutPane()
            }
        }
    }

    private var title: Text {
        switch navigator.place.page {
        case .folder(let id): model.snapshot.folder(id).map { Text(verbatim: $0.name) } ?? Text(SettingsPane.folders.title)
        case .gitHandoff: Text("Git Handoff")
        case .server(let id): model.snapshot.server(id).map { Text(verbatim: $0.name) } ?? Text(SettingsPane.servers.title)
        case nil: Text(navigator.place.pane.title)
        }
    }
}
