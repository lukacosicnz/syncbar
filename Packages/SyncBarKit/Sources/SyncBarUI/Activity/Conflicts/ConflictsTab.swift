import SwiftUI
import SyncCore

/// Files that were changed on both sides before they could sync, with a choice for each.
struct ConflictsTab: View {
    var list: LoadedList<ConflictedFile>
    @Binding var filter: ActivityFilter

    @Environment(AppModel.self) private var model
    @State private var decision: ConflictDecision?
    @State private var failure: InlineFailure?
    /// Those that are being settled. That takes a moment if there are many.
    @State private var settling: Set<ConflictedFile.ID> = []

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
        .confirmationDialog(decision?.title ?? Text(verbatim: ""), isPresented: Binding { decision != nil } set: { if !$0 { decision = nil } }, presenting: decision) { decision in
            Button(decision.button) { Task { await settle(decision) } }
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
            Placeholder { ContentUnavailableView("No Conflicts", systemImage: "checkmark.circle", description: Text("If a file changes on both sides before it could sync, both versions are kept and show up here.")) }
        }
    }

    private func cards(_ files: [ConflictedFile]) -> some View {
        let complete = files.filter(\.hasBoth)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    Text("Both sides changed these files before they could sync. Nothing was lost: the newer version stayed in place, and the other one was set aside next to it.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if complete.count > 1 {
                        Spacer(minLength: 0)
                        Button("Keep All Current…") { decide(complete, .keepCurrent) }.disabled(!settling.isEmpty)
                    }
                }
                .padding(.horizontal, 4)
                ForEach(files) { file in
                    ConflictCard(file: file, thisDevice: model.snapshot.thisDevice?.name) { decide([file], $0) }
                        .disabled(settling.contains(file.id))
                }
            }
            .padding(16)
        }
    }

    private func decide(_ files: [ConflictedFile], _ choice: ConflictChoice) {
        decision = ConflictDecision(files: files, choice: choice, thisDevice: model.snapshot.thisDevice?.name)
    }

    private func settle(_ decision: ConflictDecision) async {
        let files = Set(decision.files.map(\.id))
        settling.formUnion(files)
        defer { settling.subtract(files) }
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
