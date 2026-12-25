import SwiftUI

extension SettingsPane {
    var title: LocalizedStringKey {
        switch self {
        case .general: "General"
        case .folders: "Folders"
        case .servers: "Servers"
        case .speed: "Speed"
        case .notifications: "Notifications"
        case .syncthing: "Syncthing"
        case .about: "About"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .folders: "folder.fill"
        case .servers: "server.rack"
        case .speed: "gauge.with.dots.needle.67percent"
        case .notifications: "bell.badge.fill"
        case .syncthing: "arrow.triangle.2.circlepath"
        case .about: "info"
        }
    }

    /// Green, orange and red are left out on purpose: in this app they always mean a status.
    var tint: Color {
        switch self {
        case .general, .about: .gray
        case .folders: Palette.mac
        case .servers: Palette.server
        case .speed: .teal
        case .notifications: .purple
        case .syncthing: .indigo
        }
    }
}
