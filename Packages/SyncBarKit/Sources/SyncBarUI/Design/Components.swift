import AppKit
import SwiftUI
import SyncCore
import UniformTypeIdentifiers

/// A quiet rounded container. Sits on glass, so it is a plain translucent fill rather than more glass.
struct Card<Content: View>: View {
    var padding: CGFloat = 12
    var tint: Color?
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tint.map { AnyShapeStyle($0.opacity(0.14)) } ?? AnyShapeStyle(.primary.opacity(0.055)), in: .rect(cornerRadius: Metrics.cardRadius, style: .continuous))
    }
}

/// Icon as Finder shows it for this kind of file. Looks at the name only: touching the file itself could
/// trigger a privacy prompt for this app.
struct FileIcon: View {
    var name: String
    var isDirectory = false
    var size: CGFloat = 18

    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(for: type)).resizable().interpolation(.high).frame(width: size, height: size).accessibilityHidden(true)
    }
    private var type: UTType {
        if isDirectory { return .folder }
        let ext = (name as NSString).pathExtension.lowercased()
        // Officially these are MPEG transport streams. Among synced files they are nearly always TypeScript.
        if ["ts", "tsx", "mts", "cts"].contains(ext) { return .sourceCode }
        return ext.isEmpty ? .data : UTType(filenameExtension: ext) ?? .data
    }
}

/// Copies text and confirms it with a checkmark.
struct CopyButton: View {
    var title: String = "Copy"
    var text: String
    /// Kept out of the history of clipboard managers.
    var isSecret = false
    @State private var didCopy = false

    var body: some View {
        Button(didCopy ? "Copied" : title, systemImage: didCopy ? "checkmark" : "document.on.document") {
            if isSecret { SecretPasteboard.copy(text) } else {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            didCopy = true
        }
        .contentTransition(.symbolEffect(.replace))
        .task(id: didCopy) {
            guard didCopy else { return }
            try? await Task.sleep(for: .seconds(1.6))
            didCopy = false
        }
    }
}

/// A coloured dot plus words, so the state never depends on colour alone.
struct StatusLabel: View {
    var text: String
    var tone: StatusTone

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(tone.color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(text)
        }
    }
}

/// The confirmation shared by every action that changes or discards files.
struct ProblemConfirmation: Identifiable, Equatable {
    var action: ProblemAction
    var problem: Problem
    var id: String { problem.id }

    var title: String {
        switch action {
        case .restoreMarker: "Continue syncing this folder?"
        case .revertLocalChanges: "Undo the changes made on this Mac?"
        case .overrideServerChanges: "Replace the changes made on the server?"
        default: action.label
        }
    }
    var message: String {
        switch action {
        case .restoreMarker: "Check the folder in Finder first. If files are missing from it, Syncthing will treat them as deleted and remove them from the server too."
        case .revertLocalChanges: "Files you changed or added in this folder are replaced with the server’s version or deleted. This can’t be undone."
        case .overrideServerChanges: "Files that were changed or added on the server are replaced with this Mac’s version or deleted there. This can’t be undone."
        default: ""
        }
    }
    var button: String {
        switch action {
        case .restoreMarker: "Continue Syncing"
        case .revertLocalChanges: "Undo Changes"
        case .overrideServerChanges: "Replace on Server"
        default: action.label
        }
    }
}
