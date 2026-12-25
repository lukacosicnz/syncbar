import SwiftUI
import SyncCore

/// Root of the settings window.
public struct SettingsView: View {
    private struct Request: Equatable {
        var pane: SettingsPane
        var focus: SettingsFocus?
    }

    private let request: Request?
    @State private var navigator: SettingsNavigator
    @State private var options = EngineOptionsEditor()
    @State private var innerRouter = WindowRouter()
    @FocusState private var isSidebarFocused: Bool
    @Environment(WindowRouter.self) private var router

    /// Values that differ from the previous ones move a window that is already open.
    public init(pane: SettingsPane = .general, focus: SettingsFocus? = nil) {
        request = Request(pane: pane, focus: focus)
        _navigator = State(initialValue: SettingsNavigator(pane: pane, focus: focus))
    }

    public init(navigator: SettingsNavigator) {
        request = nil
        _navigator = State(initialValue: navigator)
    }

    public var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            SettingsSidebar()
                .focused($isSidebarFocused)
                // In this order: removing the button last would discard the width.
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(SettingsMetrics.sidebarWidth)
        } detail: {
            SettingsDetail()
        }
        .frame(minWidth: SettingsMetrics.minimumSize.width, minHeight: SettingsMetrics.minimumSize.height)
        .sheet(item: $navigator.sheet) { SettingsSheet(sheet: $0).failureAlert() }
        .failureAlert(isActive: navigator.sheet == nil)
        .environment(navigator)
        .environment(options)
        .environment(innerRouter)
        .onAppear(perform: connectRouter)
        // Otherwise the first text field of a page is selected as soon as the window opens, ready to be overwritten.
        .task { isSidebarFocused = true }
        .onChange(of: request) { if let request { navigator.open(request.pane, focus: request.focus) } }
    }

    /// Links to settings that are followed inside this window stay in it; everything else goes to the app.
    private func connectRouter() {
        innerRouter.openSettings = { [navigator] in navigator.open($0, focus: $1) }
        innerRouter.openActivity = { [router] in router.openActivity($0) }
        innerRouter.openSetup = { [router] in router.openSetup($0) }
        innerRouter.openAccessHelp = { [router] in router.openAccessHelp() }
        innerRouter.closePanel = { [router] in router.closePanel() }
        innerRouter.closeSetup = { [router] in router.closeSetup() }
        innerRouter.quit = { [router] in router.quit() }
    }
}

enum SettingsMetrics {
    static let sidebarWidth: CGFloat = 215
    static let minimumSize = CGSize(width: 720, height: 480)
    /// Rows get hard to follow from label to control when a form is much wider than this.
    static let readableWidth: CGFloat = 720
}

private struct SettingsSheet: View {
    var sheet: SettingsNavigator.Sheet
    @Environment(AppModel.self) private var model

    var body: some View {
        switch sheet {
        case .addFolder(let path): AddFolderSheet(path: path)
        case .acceptFolder(let request): AddFolderSheet(request: request, former: formerPlace(request))
        case .ignorePatterns(let folderID): IgnorePatternsSheet(folderID: folderID)
        case .connectServers(let link): ConnectServersSheet(link: link)
        case .log: EngineLogSheet()
        }
    }

    private func formerPlace(_ request: IncomingRequest) -> String? {
        if case .folder(let id, _, _, _, _) = request { model.snapshot.formerFolders[id] } else { nil }
    }
}
