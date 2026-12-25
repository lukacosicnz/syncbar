import AppKit
import SwiftUI
import SyncCore

/// File history: what happens to files on this Mac when the server changes or deletes them.
struct FolderHistorySection: View {
    var folder: Folder
    @Binding var versioning: FolderSettings.Versioning
    @State private var hasNoVersions = false

    private enum Kind: Hashable { case off, trash, copies, staggered, custom }

    var body: some View {
        Section {
            Picker(selection: kind) {
                Text("None").tag(Kind.off)
                Text("The last one").tag(Kind.trash)
                Text("A number of them").tag(Kind.copies)
                Text("Fewer over time").tag(Kind.staggered)
                if case .custom = versioning { Text("Set up in Syncthing").tag(Kind.custom) }
            } label: {
                Text("Keep old versions")
                Text(explanation)
            }
            switch versioning {
            case .trash(let days):
                PresetPicker("Delete them after", value: Binding { days } set: { versioning = .trash(days: $0) }, presets: Self.ages, label: Self.age)
            case .simple(let copies):
                PresetPicker("Versions per file", value: Binding { copies } set: { versioning = .simple(copies: $0) }, presets: [1, 2, 3, 5, 10, 20, 50], label: { $0.formatted() })
            case .staggered(let days):
                PresetPicker("Delete them after", value: Binding { days } set: { versioning = .staggered(maxDays: $0) }, presets: Self.ages, label: Self.age)
            case .off, .custom:
                EmptyView()
            }
            if versioning != .off {
                LabeledContent {
                    Button("Show in Finder", action: showVersions)
                } label: {
                    Text("Where they are")
                    Text(hasNoVersions ? "Nothing has been replaced or deleted yet." : "In a hidden folder named .stversions, on this Mac only.")
                }
            }
        } header: {
            Text("File history")
        } footer: {
            Text("Protects files on this Mac that the server changes or deletes. For files you change here, turn on file history on the server.")
        }
    }

    private static let ages = [7, 14, 30, 90, 180, 365, 0]
    private static func age(_ days: Int) -> String {
        switch days {
        case 0: "Never"
        case 365: "1 year"
        default: days == 1 ? "1 day" : "\(days) days"
        }
    }

    private var kind: Binding<Kind> {
        Binding {
            switch versioning {
            case .off: .off
            case .trash: .trash
            case .simple: .copies
            case .staggered: .staggered
            case .custom: .custom
            }
        } set: { new in
            switch new {
            case .off: versioning = .off
            case .trash: versioning = .trash(days: 30)
            case .copies: versioning = .simple(copies: 5)
            case .staggered: versioning = .staggered(maxDays: 365)
            case .custom: break
            }
        }
    }

    private var explanation: LocalizedStringKey {
        switch versioning {
        case .off: "When the server changes or deletes a file, the version on this Mac is gone."
        case .trash: "The previous version of each file is kept when it’s replaced or deleted."
        case .simple: "Every replaced or deleted version is kept, up to a limit per file."
        case .staggered: "One version an hour for a day, one a day for a month, then one a week."
        case .custom(let type): "Uses “\(type)” versioning, which can only be changed in Syncthing’s web interface."
        }
    }

    /// Finder does the looking: reading a protected folder from here could bring up a privacy prompt.
    private func showVersions() {
        NSWorkspace.shared.open(folder.url.appending(path: ".stversions", directoryHint: .isDirectory), configuration: .init()) { _, error in
            let isMissing = error != nil
            Task { @MainActor in hasNoVersions = isMissing }
        }
    }
}
