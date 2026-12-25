import SwiftUI
@testable import SyncBarUI
import SyncCore

/// What lies behind the panel. It is made of glass, so this matters.
struct Backdrop: View {
    var dark: Bool
    /// A text document instead of a wallpaper: the harder case.
    var isPage = false

    var body: some View {
        if isPage { page } else { wallpaper }
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(0..<40, id: \.self) { row in
                Text(verbatim: String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 2)).font(row % 7 == 0 ? .title.bold() : .body).lineLimit(1)
            }
        }
        .foregroundStyle(dark ? .white : .black)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(dark ? Color(white: 0.12) : .white)
        .ignoresSafeArea()
    }

    private var wallpaper: some View {
        MeshGradient(width: 3, height: 3, points: [[0, 0], [0.5, 0], [1, 0], [0, 0.5], [0.6, 0.4], [1, 0.5], [0, 1], [0.5, 1], [1, 1]],
                     colors: dark ? [.indigo, .blue, .teal, .black, .indigo, .blue, .black, .purple, .black] : [.cyan, .mint, .yellow, .blue, .white, .orange, .indigo, .pink, .orange])
            .overlay(dark ? .black.opacity(0.35) : .white.opacity(0.25))
            .ignoresSafeArea()
    }
}

/// The shadow of a window. The system doesn't draw one for windows that lie below everything else.
struct WindowShadow: View {
    var size: CGSize
    private let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)

    var body: some View {
        shape.fill(.black.shadow(.drop(color: .black.opacity(0.4), radius: 24, y: 14)))
            // Only around the window: some let what is behind them shine through.
            .overlay { shape.fill(.black).padding(1).blendMode(.destinationOut) }
            .compositingGroup()
            .frame(width: size.width, height: size.height)
    }
}

/// A made-up desktop with a menu bar that has the app's icon in it.
struct Desktop: View {
    var model: AppModel
    var dark: Bool
    static let menuBarHeight: CGFloat = 30

    var body: some View {
        Backdrop(dark: dark).overlay(alignment: .topLeading) {
            HStack(spacing: 20) {
                Text(verbatim: "SyncBar").fontWeight(.bold)
                ForEach(["File", "Edit", "View", "Window"], id: \.self) { Text(verbatim: $0) }
                Spacer()
                Image(nsImage: MenuBarIcon.image(MenuBarIcon.glyph(for: model.snapshot), text: MenuBarIcon.text(for: model.snapshot, model.settings)))
                ForEach(["wifi", "battery.75percent", "switch.2"], id: \.self) { Image(systemName: $0) }
                Text(verbatim: "9:41 AM")
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(dark ? .white : .black)
            .padding(.horizontal, 22)
            .frame(height: Self.menuBarHeight)
        }
        .ignoresSafeArea()
    }
}

/// Every state of the mark at every size it is used.
struct MarksSheet: View {
    private let looks: [(String, StatusEmblem.Look)] = [
        ("In sync", .inSync), ("Working", .working(0.43)), ("Busy", .working(nil)), ("Paused", .paused),
        ("Server missing", .serverMissing), ("Off", .off), ("Caution", .alert(.caution)), ("Critical", .alert(.critical)),
    ]
    private let glyphs: [MenuBarIcon.Glyph] = [.inSync, .working(level: 2, isLifted: false), .working(level: 5, isLifted: true), .working(level: 9, isLifted: false), .paused, .serverMissing, .off, .alert]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(96)), count: 4), spacing: 16) {
                ForEach(looks, id: \.0) { name, look in
                    VStack(spacing: 6) { StatusEmblem(look: look); Text(name).font(.caption) }
                }
            }
            HStack(spacing: 16) { ForEach(glyphs, id: \.self) { Image(nsImage: MenuBarIcon.image($0)) } }
            HStack(spacing: 24) { ForEach(glyphs, id: \.self) { Image(nsImage: MenuBarIcon.image($0)).resizable().frame(width: 36, height: 36) } }
        }
        .padding(24)
        .background(.regularMaterial, in: .rect(cornerRadius: 20))
    }
}
