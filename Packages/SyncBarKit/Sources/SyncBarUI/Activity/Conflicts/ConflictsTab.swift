import SwiftUI
import SyncCore

/// Files that were changed on both sides before they could sync, with a choice for each.
struct ConflictsTab: View {
    var list: LoadedList<ConflictedFile>
    @Binding var filter: ActivityFilter

    @Environment(AppModel.self) private var model
    @State private var decision: ConflictDecision?
    @State private var failure: InlineFailure?
    @State private var settling = false

    var body: some View {
        let files = list.items.filter { filter.matches(folderID: $0.folderID, path: $0.path) }
        Group {
            if !model.snapshot.engine.isRunning {
                StatusPlaceholder()
            } else if files.isEmpty {
                placeholder
            } else {
                cards(files)
            }
        }
        .confirmationDialog(decision?.title ?? Text(verbatim: ""), isPresented: Binding { decision != nil } set: { if !$0 { decision = nil } }, titleVisibility: .visible, presenting: decision) { decision in
            Button(decision.button, role: decision.destructive ? .destructive : nil) { Task { await settle(decision) } }
            Button("Cancel", role: .cancel) {}
        } message: { $0.message }
        .failureAlert($failure)
    }

    @ViewBuilder private var placeholder: some View {
        switch list.phase {
        case .loading: LoadingPlaceholder()
        case .failed(let failure): FailurePlaceholder(failure: failure) { list.reload() }
        case .ready where filter.isActive && !list.items.isEmpty: NothingFound(filter: $filter)
        case .ready:
            Placeholder { ContentUnavailableView("No Conflicts", systemImage: "checkmark.circle", description: Text("Conflict copies in synced files will appear here for review.")) }
        }
    }

    private func cards(_ files: [ConflictedFile]) -> some View {
        let git = Dictionary(grouping: files.filter { $0.gitDirectory != nil }, by: \.folderID)
        let ordinary = files.filter { $0.gitDirectory == nil }
        let complete = ordinary.filter(\.hasBoth)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(model.snapshot.folders) { folder in
                    if let items = git[folder.id] { GitConflictCard(folder: folder, files: items, refresh: list.reload) }
                }
                if !ordinary.isEmpty {
                    HStack(spacing: 12) {
                        Text("Review your files").font(.headline)
                        Spacer()
                        if complete.count > 1 {
                            Button("Trash \(complete.count) Conflict Copies…") { decide(complete, .keepCurrent) }
                                .disabled(settling)
                                .help("Keep the current files for the visible pairs. Git data and incomplete pairs are excluded.")
                        }
                        Button("Refresh", systemImage: "arrow.clockwise") { list.reload() }
                    }
                    Text("Open the files to compare them. If you’re unsure, Keep Both gives the copy a new name. Replacing or trashing a file can affect other devices too.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(ordinary) { file in
                    ConflictCard(file: file, thisDevice: model.snapshot.thisDevice?.name) { decide([file], $0) }
                        .disabled(settling)
                }
            }
            .padding(16)
        }
    }

    private func decide(_ files: [ConflictedFile], _ choice: ConflictChoice) {
        decision = ConflictDecision(files: files, choice: choice)
    }

    private func settle(_ decision: ConflictDecision) async {
        settling = true
        defer { settling = false }
        for file in decision.files {
            switch await model.attempt(.other("conflict:" + file.id), failureTitle: "The conflict in “\(ItemPath(file.path).name)” couldn’t be resolved", { try await $0.resolve(file, decision.choice) }) {
            case .done: withAnimation(.smooth(duration: 0.3)) { list.remove(file.id) }
            case .cancelled: return
            case .failed(let reason):
                failure = reason
                return list.reload()
            }
        }
    }
}
