import Observation
import SyncCore
import SyncthingKit

/// Where the settings window is and how it got there: a pane, possibly a page inside it, and a sheet on
/// top. Back and forward work across panes, as in System Settings.
///
/// The app shell can keep one and use `open` to send a window that is already on screen somewhere else.
@Observable
public final class SettingsNavigator {
    enum Page: Hashable {
        case folder(String)
        case gitHandoff(String)
        case server(DeviceID)
    }

    struct Place: Hashable {
        var pane: SettingsPane
        var page: Page?
    }

    enum Sheet: Identifiable, Equatable {
        case addFolder(path: String?)
        /// Add a folder that a server offers.
        case acceptFolder(IncomingRequest)
        case ignorePatterns(folderID: String)
        case connectServers(ServerLink)
        case log

        var id: String {
            switch self {
            case .addFolder: "add-folder"
            case .acceptFolder(let request): "accept-\(request.id)"
            case .ignorePatterns(let folderID): "ignore-patterns-\(folderID)"
            case .connectServers(let link): "connect-\(link.id)"
            case .log: "log"
            }
        }
    }

    private(set) var place: Place
    var sheet: Sheet?
    private var past: [Place] = []
    private var future: [Place] = []

    public init(pane: SettingsPane = .general, focus: SettingsFocus? = nil) {
        place = Place(pane: pane)
        open(pane, focus: focus)
    }

    public func open(_ pane: SettingsPane, focus: SettingsFocus? = nil) {
        let page: Page? = switch focus {
        case .folder(let id), .ignorePatterns(let id): .folder(id)
        case .gitHandoff(let id): .gitHandoff(id)
        case .server(let id): .server(id)
        case .addFolder, .acceptFolder, .log, nil: nil
        }
        // A page opened from elsewhere still has its list to go back to.
        if page != nil, place.pane != pane { show(Place(pane: pane)) }
        if case .gitHandoff(let id) = page, place.page != page { open(.folder(id)) }
        show(Place(pane: pane, page: page))

        switch focus {
        case .ignorePatterns(let id): present(.ignorePatterns(folderID: id))
        case .addFolder(let path): present(.addFolder(path: path))
        case .acceptFolder(let request): present(.acceptFolder(request))
        case .log: present(.log)
        case .folder, .server, .gitHandoff, nil: break
        }
    }

    func open(_ page: Page) { show(Place(pane: place.pane, page: page)) }

    /// Leaves an open sheet alone: it may hold something the person hasn't saved.
    func present(_ sheet: Sheet) {
        if self.sheet == nil { self.sheet = sheet }
    }

    // MARK: History

    var canGoBack: Bool { !past.isEmpty }
    var canGoForward: Bool { !future.isEmpty }

    func goBack() {
        guard let previous = past.popLast() else { return }
        future.append(place)
        place = previous
    }

    func goForward() {
        guard let next = future.popLast() else { return }
        past.append(place)
        place = next
    }

    /// Leaves a page whose subject is gone, and forgets it: going back or forward to it makes no sense.
    func close(_ page: Page) {
        if case .folder(let id) = page { close(.gitHandoff(id)) }
        past.removeAll { $0.page == page }
        future.removeAll { $0.page == page }
        guard place.page == page else { return }
        place = past.popLast() ?? Place(pane: place.pane)
    }

    private func show(_ new: Place) {
        guard new != place else { return }
        past.append(place)
        future = []
        place = new
    }
}
