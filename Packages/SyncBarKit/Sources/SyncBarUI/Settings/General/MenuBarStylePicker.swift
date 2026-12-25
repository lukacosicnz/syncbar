import SwiftUI
import SyncCore

/// Chooses what stands next to the menu bar icon by showing it.
struct MenuBarStylePicker: View {
    @Binding var style: AppSettings.MenuBarStyle

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Show in the menu bar")
                Text("Speed and progress appear while files are moving.").font(.subheadline).foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                ForEach(AppSettings.MenuBarStyle.allCases, id: \.self) { option in
                    MenuBarStyleOption(option: option, isSelected: option == style) { style = option }
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Show in the menu bar")
    }
}

private struct MenuBarStyleOption: View {
    var option: AppSettings.MenuBarStyle
    var isSelected: Bool
    var select: () -> Void

    var body: some View {
        Button(action: select) {
            VStack(spacing: 7) {
                MenuBarPreview(style: option)
                    .clipShape(.rect(cornerRadius: 9, style: .continuous))
                    .padding(3)
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(.tint, lineWidth: 2.5)
                            .opacity(isSelected ? 1 : 0)
                    }
                Text(option.label).font(.subheadline).fontWeight(isSelected ? .semibold : .regular)
            }
            .frame(maxWidth: .infinity)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A piece of menu bar with the item in it. Shows the real numbers while something is syncing and a
/// representative moment otherwise, since an idle item looks the same in every style.
private struct MenuBarPreview: View {
    var style: AppSettings.MenuBarStyle
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(colors: [Palette.mac.opacity(0.75), Palette.server.opacity(0.75)], startPoint: .topLeading, endPoint: .bottomTrailing)
            ViewThatFits(in: .horizontal) {
                items(neighbours: ["wifi", "switch.2"])
                items(neighbours: ["wifi"])
                items(neighbours: [])
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .frame(height: 24)
            .background(.black.opacity(0.18))
        }
        .frame(height: 46)
        .accessibilityHidden(true)
    }

    private func items(neighbours: [String]) -> some View {
        HStack(spacing: 9) {
            Image(nsImage: MenuBarIcon.image(glyph, text: text)).renderingMode(.template).foregroundStyle(.white)
            ForEach(neighbours, id: \.self) { Image(systemName: $0).font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.55)) }
        }
    }

    private var isSyncing: Bool { model.snapshot.status == .syncing }
    private var glyph: MenuBarIcon.Glyph { isSyncing ? MenuBarIcon.glyph(for: model.snapshot) : .working(level: 5, isLifted: false) }

    private var text: MenuBarIcon.Text? {
        var settings = model.settings
        settings.menuBarStyle = style
        if let now = MenuBarIcon.text(for: model.snapshot, settings) { return now }
        switch style {
        case .icon: return nil
        case .iconAndSpeed: return .speeds(download: Format.rate(12_400_000, inBits: settings.showsSpeedInBits), upload: Format.rate(1_800_000, inBits: settings.showsSpeedInBits))
        case .iconAndProgress: return .progress("43%")
        }
    }
}

extension AppSettings.MenuBarStyle {
    var label: LocalizedStringKey {
        switch self {
        case .icon: "Icon only"
        case .iconAndSpeed: "Speed"
        case .iconAndProgress: "Progress"
        }
    }
}
