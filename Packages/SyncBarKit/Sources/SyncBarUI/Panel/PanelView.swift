import SwiftUI
import SyncCore

/// Contents of the menu bar panel: how things are, what is moving, what needs attention, and the servers and
/// folders behind it. Header and footer stay put; the part in between scrolls when it doesn't fit.
public struct PanelView: View {
    /// The most the screen has room for.
    private var maxHeight: CGFloat
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var contentHeight: CGFloat = 0
    @State private var chromeHeight: CGFloat = 130

    public init(maxHeight: CGFloat = 860) { self.maxHeight = maxHeight }

    public var body: some View {
        let limit = max(160, maxHeight - chromeHeight)
        VStack(spacing: 10) {
            PanelHeader()
            ScrollView {
                VStack(spacing: 10) { content }
                    .onGeometryChange(for: CGFloat.self, of: \.size.height, action: adapt)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(contentHeight > limit ? .automatic : .never)
            .frame(height: min(contentHeight, limit))
            // A row cut in half by a hard edge looks like a mistake; fading out says there is more.
            .mask { FadingEdge(isActive: contentHeight > limit) }
            PanelFooter()
        }
        .padding(Metrics.panelPadding)
        .frame(width: Metrics.panelWidth)
        .panelGlass()
        .animation(.smooth(duration: 0.3), value: Layout(model.snapshot, hasFailure: model.failure != nil))
    }

    /// The lower edge moves along with what grows or shrinks above it, except when the panel is laid out for the first time.
    private func adapt(to height: CGFloat) {
        withAnimation(contentHeight == 0 || reduceMotion ? nil : .smooth(duration: 0.3)) { contentHeight = height }
    }

    @ViewBuilder private var content: some View {
        let snapshot = model.snapshot
        PanelNotices()
        if snapshot.engine.isRunning, !snapshot.servers.isEmpty { ThroughputCard() }
        if !snapshot.servers.isEmpty { ServerList() }
        if !snapshot.folders.isEmpty { FolderList() }
        let groups = snapshot.folders.map { HandoffGroup($0, snapshot: snapshot) }.filter(\.isVisible)
        if !groups.isEmpty { GitHandoffList(groups: groups) }
        if !snapshot.activity.isEmpty { PanelRecents() }
    }

    /// What is on screen, as opposed to the numbers in it: only a change here moves things around.
    private struct Layout: Equatable {
        var phase: EnginePhase
        var servers: Int
        var folders: Int
        var gitHandoffs: Int
        var gitHandoffAttention: Int
        var notices: [String]
        var isMoving: Bool
        var hasFailure: Bool

        init(_ snapshot: SyncSnapshot, hasFailure: Bool) {
            phase = snapshot.engine.phase
            servers = snapshot.servers.count
            folders = snapshot.folders.count
            let groups = snapshot.folders.map { HandoffGroup($0, snapshot: snapshot) }.filter(\.isVisible)
            gitHandoffs = groups.count
            gitHandoffAttention = groups.reduce(0) { $0 + $1.attentionCount }
            notices = snapshot.problems.map(\.id) + snapshot.requests.map(\.id)
            isMoving = ThroughputCard.showsChart(snapshot)
            self.hasFailure = hasFailure
        }
    }
}

extension View {
    /// Glass, but dense enough to read small text over whatever happens to be behind it: the panel opens on
    /// top of documents and web pages, not just wallpapers. (A tint on the glass itself only turns it grey.)
    func panelGlass() -> some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous)
        return background(PanelTint.color, in: shape).glassEffect(.regular, in: shape).background { OuterShadow(shape: shape) }
    }
}

/// A shadow that stays outside its shape. An ordinary one would also lie under the glass and darken it.
private struct OuterShadow<Outline: InsettableShape>: View {
    var shape: Outline
    var body: some View {
        shape.fill(.black)
            .shadow(color: .black.opacity(0.24), radius: 16, y: 7)
            .shadow(color: .black.opacity(0.14), radius: 1.5, y: 0.5)
            .mask {
                Rectangle().padding(-60).overlay { shape.blendMode(.destinationOut) }.compositingGroup()
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct FadingEdge: View {
    var isActive: Bool
    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
            if isActive { LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 22) }
        }
    }
}

/// A titled group of rows.
struct PanelSection<Rows: View, Accessory: View>: View {
    var title: LocalizedStringKey
    @ViewBuilder var rows: Rows
    @ViewBuilder var accessory: Accessory

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
                Spacer()
                accessory
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            Card(padding: 4) { VStack(spacing: 0) { rows } }
        }
    }
}

/// A row that lights up under the pointer and can show its controls only then.
struct PanelRow<Content: View, Actions: View>: View {
    /// What VoiceOver reads for the row as a whole.
    var label: String
    var value: String
    var action: () -> Void
    @ViewBuilder var content: (_ isActive: Bool) -> Content
    /// Everything else that can be done with it: a menu for the mouse, actions for VoiceOver.
    @ViewBuilder var actions: Actions
    @State private var isHovered = false
    @FocusState private var isFocused: Bool
    @Environment(PanelPresentation.self) private var presentation: PanelPresentation?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius - 4, style: .continuous)
        content(isHovered || isFocused)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(isHovered ? 0.07 : 0), in: shape)
            .contentShape(.rect)
            .contentShape(.focusEffect, shape)
            .onHover { isHovered = $0 }
            // A window that disappears below the pointer doesn't say that the pointer is gone.
            .onChange(of: presentation?.isShown) { isHovered = false }
            .onTapGesture(perform: action)
            .animation(.easeOut(duration: 0.12), value: isHovered)
            // Like a button: reachable with Tab if keyboard navigation is on in System Settings.
            .focusable(interactions: .activate)
            .focused($isFocused)
            .onKeyPress(keys: [.space, .return]) { _ in
                action()
                return .handled
            }
            .contextMenu { actions }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityValue(Text(verbatim: value))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, action)
            .accessibilityActions { actions }
    }
}

/// A small round button for rows and headers.
struct IconButton: View {
    var title: LocalizedStringKey
    var symbol: String
    var action: () -> Void

    init(_ title: LocalizedStringKey, systemImage: String, action: @escaping () -> Void) {
        self.title = title
        symbol = systemImage
        self.action = action
    }

    var body: some View {
        Button(title, systemImage: symbol, action: action).buttonStyle(QuietIconStyle()).help(title)
    }
}

struct QuietIconStyle: ButtonStyle {
    var size: CGFloat = 24

    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration, size: size) }

    private struct Look: View {
        var configuration: Configuration
        var size: CGFloat
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .labelStyle(.iconOnly)
                .font(.system(size: size * 0.54, weight: .medium))
                .foregroundStyle(isHovered || configuration.isPressed ? .primary : .secondary)
                .frame(width: size, height: size)
                .background(.primary.opacity(configuration.isPressed ? 0.16 : isHovered ? 0.09 : 0), in: .circle)
                .contentShape(.circle)
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { isHovered = $0 }
        }
    }
}

private enum PanelTint {
    static let color = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 0.1, alpha: 0.55) : NSColor(white: 0.97, alpha: 0.55)
    })
}
