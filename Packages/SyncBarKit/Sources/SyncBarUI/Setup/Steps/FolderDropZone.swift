import SwiftUI

/// Takes a folder dragged from Finder. The whole area is also a button that opens the file dialog.
struct FolderDropZone: View {
    var onDrop: (URL) -> Void
    var onChoose: () -> Void

    @State private var isTargeted = false

    var body: some View {
        Button(action: onChoose) {
            VStack(spacing: 8) {
                Image(nsImage: NSWorkspace.shared.icon(for: .folder)).resizable().interpolation(.high)
                    .frame(width: 72, height: 72)
                    .scaleEffect(isTargeted ? 1.12 : 1)
                    .accessibilityHidden(true)
                Text(isTargeted ? "Let go to choose it" : "Drag a folder here").font(.headline).contentTransition(.opacity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(.rect(cornerRadius: 20))
        }
        .buttonStyle(.plain)
        .background(isTargeted ? AnyShapeStyle(Palette.mac.opacity(0.12)) : AnyShapeStyle(.primary.opacity(0.035)), in: .rect(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(isTargeted ? AnyShapeStyle(Palette.mac) : AnyShapeStyle(.tertiary), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
        }
        .frame(width: SetupMetrics.contentWidth)
        .frame(minHeight: 120, maxHeight: 190)
        .dropDestination(for: URL.self) { urls, _ in
            // A file may pass, because the next page says what's wrong with it. A web address would look like a path there.
            if let url = urls.first(where: \.isFileURL) { onDrop(url) }
        }
        .onDropSessionUpdated { session in
            withAnimation(.smooth(duration: 0.2)) {
                switch session.phase {
                case .entering, .active: isTargeted = true
                default: isTargeted = false
                }
            }
        }
        .accessibilityLabel("Choose a folder")
        .accessibilityHint("Opens a file dialog. You can also drag a folder here.")
    }
}

/// Folders the server already has.
struct OfferedFolders: View {
    var offers: [FolderChoice.Offer]
    var onAccept: (FolderChoice.Offer) -> Void
    private static let rowHeight: CGFloat = 46

    var body: some View {
        Card(padding: 0) {
            // The drop zone below has to stay in sight, so a long list scrolls.
            if offers.count > 3 { ScrollView { rows }.frame(height: Self.rowHeight * 3.5).fadesWhereItContinues() } else { rows }
        }
        .frame(width: SetupMetrics.contentWidth)
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(offers) { offer in
                HStack(spacing: 10) {
                    FileIcon(name: offer.name, isDirectory: true, size: 26)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(offer.name).fontWeight(.medium).lineLimit(1)
                        HStack(spacing: 8) {
                            Group {
                                if let location = offer.location { Text("On \(offer.serverName): \(location)") } else { Text("Offered by \(offer.serverName)") }
                            }
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            if offer.isEncrypted { EncryptedLabel() }
                        }
                    }
                    Spacer()
                    Button("Use This Folder") { onAccept(offer) }
                }
                .padding(.horizontal, 12)
                .frame(height: Self.rowHeight)
                if offer != offers.last { Divider().padding(.leading, 48) }
            }
        }
    }
}
