import SwiftUI

/// Something that went wrong or deserves a second look, in a tinted card with its own symbol.
struct Notice: View {
    enum Kind {
        case failure, warning, note

        var symbol: String {
            switch self {
            case .failure: "xmark.octagon.fill"
            case .warning: "exclamationmark.triangle.fill"
            case .note: "info.circle.fill"
            }
        }
        var color: Color {
            switch self {
            case .failure: Palette.critical
            case .warning: Palette.caution
            case .note: .secondary
            }
        }
        var spokenName: LocalizedStringKey {
            switch self {
            case .failure: "Error"
            case .warning: "Warning"
            case .note: "Note"
            }
        }
    }

    var kind: Kind
    var title: String
    var message: String?

    var body: some View {
        Card(padding: 10, tint: kind == .note ? nil : kind.color) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: kind.symbol).foregroundStyle(kind.color).accessibilityLabel(kind.spokenName)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(.medium)
                    if let message { Text(message).foregroundStyle(.secondary) }
                }
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            }
        }
        .accessibilityElement(children: .combine)
    }

    init(kind: Kind, title: String, message: String? = nil) {
        self.kind = kind
        self.title = title
        self.message = message
    }

    init(_ failure: InlineFailure) {
        self.init(kind: .failure, title: failure.message, message: failure.suggestion)
    }
}
