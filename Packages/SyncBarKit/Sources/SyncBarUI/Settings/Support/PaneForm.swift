import SwiftUI
import SyncCore

/// The body of every pane and page: a grouped form that stays readable in a wide window.
struct PaneForm<Content: View>: View {
    @ViewBuilder var content: Content
    @State private var width: CGFloat = 0

    var body: some View {
        Form { content }
            .formStyle(.grouped)
            .contentMargins(.horizontal, max(0, (width - SettingsMetrics.readableWidth) / 2), for: .scrollContent)
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
    }
}

/// White symbol on a small tinted rounded square, as in System Settings.
struct IconTile: View {
    var symbol: String
    var tint: Color
    var size: CGFloat = 20

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.55, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(tint.gradient, in: .rect(cornerRadius: size * 0.25, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A row that opens a page. Works even where nothing can be changed, because the page can still be read.
struct PageRow<Content: View>: View {
    var action: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                content
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .environment(\.isEnabled, true)
    }
}

/// A switch with a line that says what it does.
struct ExplainedToggle: View {
    var title: LocalizedStringKey
    var explanation: LocalizedStringKey
    @Binding var isOn: Bool

    init(_ title: LocalizedStringKey, _ explanation: LocalizedStringKey, isOn: Binding<Bool>) {
        self.title = title
        self.explanation = explanation
        _isOn = isOn
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            Text(title)
            Text(explanation)
        }
    }
}

/// Something worth knowing at the top of a pane or next to a setting: a symbol, a sentence or two, and what
/// can be done about it.
struct NoticeRow<Actions: View>: View {
    enum Look { case busy, symbol(String, StatusTone) }

    var look: Look
    var title: Text
    var message: Text?
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            switch look {
            case .busy:
                ProgressView().controlSize(.small).frame(width: 20)
            case .symbol(let name, let tone):
                NoticeSymbol(name: name, tint: tone.color)
            }
            VStack(alignment: .leading, spacing: 3) {
                title.fontWeight(.medium)
                message?.font(.subheadline).foregroundStyle(.secondary)
                actions.padding(.top, 5)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }
}

/// A mark inside a filled shape is white, as in the system's own alerts. Other symbols have one colour.
private struct NoticeSymbol: View {
    var name: String
    var tint: Color

    var body: some View {
        Group {
            if [".circle.fill", ".triangle.fill", ".octagon.fill"].contains(where: name.hasSuffix) {
                Image(systemName: name).symbolRenderingMode(.palette).foregroundStyle(.white, tint)
            } else {
                Image(systemName: name).symbolRenderingMode(.monochrome).foregroundStyle(tint)
            }
        }
        .font(.title3)
        .frame(width: 20)
        .accessibilityHidden(true)
    }
}

extension NoticeRow where Actions == EmptyView {
    init(look: Look, title: Text, message: Text? = nil) {
        self.init(look: look, title: title, message: message) { EmptyView() }
    }
}

/// The way out of a page: last and outside every card, like "Delete Account…" in System Settings.
struct RemovalFooter: View {
    var title: LocalizedStringKey
    var explanation: LocalizedStringKey
    var isRunning = false
    var action: () -> Void

    var body: some View {
        Section {
        } footer: {
            HStack(spacing: 10) {
                Button(title, role: .destructive, action: action).font(.body)
                if isRunning {
                    ProgressView().controlSize(.small)
                    Text("Removing…")
                } else {
                    Text(explanation)
                }
            }
            .padding(.top, 14)
        }
    }
}

/// How long ago something was, kept current while it is on screen.
struct AgoText: View {
    var date: Date
    var prefix = ""

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            Text(verbatim: prefix + Format.ago(date, now: context.date))
        }
    }
}
