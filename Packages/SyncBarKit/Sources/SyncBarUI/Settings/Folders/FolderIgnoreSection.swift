import SwiftUI
import SyncCore

/// How many ignore patterns there are, and the way to the editor.
struct FolderIgnoreSection: View {
    var folderID: String
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigator.self) private var navigator
    @State private var count: Int?

    var body: some View {
        Section("Ignored files") {
            LabeledContent {
                Button("Edit Patterns…") { navigator.present(.ignorePatterns(folderID: folderID)) }
            } label: {
                Text(summary)
            }
        }
        // Counts again when the editor closes.
        .task(id: navigator.sheet == nil && model.canEditSyncing) {
            guard model.canEditSyncing, navigator.sheet == nil else { return }
            count = (try? await model.service.ignorePatterns(folderID)).map(IgnorePatternText.ruleCount)
        }
    }

    private var summary: LocalizedStringKey {
        switch count {
        case nil: "Files that match a pattern aren’t synced."
        case 0: "Everything in this folder is synced."
        case 1: "Files that match 1 pattern aren’t synced."
        case let count?: "Files that match one of \(count) patterns aren’t synced."
        }
    }
}
