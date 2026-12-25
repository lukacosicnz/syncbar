import AppKit
import SwiftUI
import SyncCore

/// Colours with one fixed meaning each.
///
/// Blue is this Mac and everything flowing to it; orchid is the server and everything flowing there.
/// The pair was checked for colour-vision deficiencies and for contrast on light and dark surfaces, and
/// stays clear of green, orange and red, which are reserved for status.
enum Palette {
    static let mac = dynamic(light: 0x257DE0, dark: 0x338CED)
    static let server = dynamic(light: 0xC2409A, dark: 0xD35BB4)
    static let download = mac
    static let upload = server

    static let good = Color.green
    static let caution = Color.orange
    static let critical = Color.red

    /// Both halves as one: used only when everything is in sync.
    static let inSync = LinearGradient(colors: [mac, server], startPoint: .leading, endPoint: .trailing)

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(value >> 16 & 0xFF) / 255, green: CGFloat(value >> 8 & 0xFF) / 255, blue: CGFloat(value & 0xFF) / 255, alpha: 1)
        })
    }
}

extension StatusTone {
    var color: Color {
        switch self {
        case .good: Palette.good
        case .active: Palette.mac
        case .neutral: .secondary
        case .caution: Palette.caution
        case .critical: Palette.critical
        }
    }
}

enum Metrics {
    static let panelWidth: CGFloat = 348
    static let panelRadius: CGFloat = 26
    static let panelPadding: CGFloat = 12
    /// Concentric with the panel: outer radius minus padding.
    static let cardRadius: CGFloat = panelRadius - panelPadding
}
