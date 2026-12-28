import SwiftUI
import SyncCore
import SyncthingKit

/// Panes of the settings window, in sidebar order.
public enum SettingsPane: String, CaseIterable, Identifiable, Sendable {
    case general, folders, servers, speed, notifications, syncthing, about
    public var id: String { rawValue }
}

public enum ActivityTab: String, CaseIterable, Identifiable, Sendable {
    case recent, remaining, failed, conflicts
    public var id: String { rawValue }
}

/// Steps of the setup assistant.
public enum SetupStep: String, CaseIterable, Identifiable, Sendable {
    case welcome, engine, server, folder, done
    public var id: String { rawValue }
}

/// What a settings pane should show or start when it opens.
public enum SettingsFocus: Equatable, Sendable {
    case folder(String)
    case ignorePatterns(folderID: String)
    case gitHandoff(folderID: String)
    case server(DeviceID)
    /// Start adding a folder, optionally with a path (dropped on the menu bar icon, for example).
    case addFolder(path: String?)
    /// Add a folder that a server offers.
    case acceptFolder(IncomingRequest)
    /// What Syncthing has been doing.
    case log
}

/// Lets any view open windows or perform app-level actions without knowing how windows are managed.
/// The app shell fills in the closures; previews and screenshots leave them empty.
@Observable
public final class WindowRouter {
    @ObservationIgnored public var openSettings: (SettingsPane, SettingsFocus?) -> Void = { _, _ in }
    @ObservationIgnored public var openActivity: (ActivityTab) -> Void = { _ in }
    @ObservationIgnored public var openSetup: (SetupStep) -> Void = { _ in }
    /// Explains, step by step, how to let Syncthing read a protected folder.
    @ObservationIgnored public var openAccessHelp: () -> Void = {}
    @ObservationIgnored public var closePanel: () -> Void = {}
    @ObservationIgnored public var closeSetup: () -> Void = {}
    @ObservationIgnored public var quit: () -> Void = {}

    public init() {}
    public func openSettings(_ pane: SettingsPane) { openSettings(pane, nil) }
}
