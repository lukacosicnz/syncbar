import Observation
import SwiftUI
import SyncCore

/// A value that lives in Syncthing while it is being changed here.
///
/// Saving takes a moment and the snapshot follows a little later. Until it has caught up, the edited value
/// stays on screen, so a switch never flips back and forth, and quick changes build on each other instead
/// of undoing one another.
@Observable
final class PendingEdit<Value: Equatable & Sendable> {
    private(set) var value: Value?
    @ObservationIgnored private var saving: Task<Void, Never>?

    /// - Parameters:
    ///   - current: what Syncthing says right now.
    ///   - save: sends a value and reports whether that worked.
    func change(from current: @escaping () -> Value?, save: @escaping @MainActor (Value) async -> Bool, _ edit: (inout Value) -> Void) {
        guard let before = value ?? current() else { return }
        var next = before
        edit(&next)
        guard next != before else { return }
        value = next
        let earlier = saving
        saving = Task {
            await earlier?.value
            // A newer change includes this one and is sent instead.
            guard value == next else { return }
            if await save(next) { await settle(next, current) }
            if value == next { value = nil }
        }
    }

    /// Waits for the snapshot to show what was saved, but not forever: Syncthing may have adjusted it.
    private func settle(_ saved: Value, _ current: () -> Value?) async {
        for _ in 0..<30 where value == saved && current() != saved {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

/// Bindings into something that lives in Syncthing.
struct LiveDraft<Value: Equatable & Sendable> {
    /// What to show: the pending edit if there is one, otherwise the truth.
    var value: Value
    var pending: PendingEdit<Value>
    var current: () -> Value?
    var save: @MainActor (Value) async -> Bool

    init(_ fallback: Value, pending: PendingEdit<Value>, current: @escaping () -> Value?, save: @escaping @MainActor (Value) async -> Bool) {
        value = pending.value ?? fallback
        self.pending = pending
        self.current = current
        self.save = save
    }

    func change(_ edit: (inout Value) -> Void) { pending.change(from: current, save: save, edit) }

    func binding<Part>(_ part: WritableKeyPath<Value, Part>) -> Binding<Part> {
        Binding { value[keyPath: part] } set: { new in change { $0[keyPath: part] = new } }
    }
}

/// Syncthing's own options. Several panes change them, so they share one editor: otherwise a quick change in
/// one pane could overwrite the last one made in another.
@Observable
final class EngineOptionsEditor {
    private let pending = PendingEdit<EngineOptions>()

    /// `nil` until Syncthing has answered.
    func draft(_ model: AppModel) -> LiveDraft<EngineOptions>? {
        guard let options = model.snapshot.options else { return nil }
        return LiveDraft(options, pending: pending, current: { model.snapshot.options }) { options in
            await model.perform(.other("engine-options"), failureTitle: "Couldn’t save the change") { try await $0.setEngineOptions(options) }
        }
    }
}
