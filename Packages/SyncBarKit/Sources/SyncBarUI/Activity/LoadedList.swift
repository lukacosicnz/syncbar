import Observation
import SyncCore

/// A list that the service has to be asked for.
///
/// It is read again when something it depends on has changed in the snapshot, but not more often than every
/// few seconds: while files are syncing, the snapshot changes all the time.
@Observable
final class LoadedList<Item: Identifiable & Sendable> {
    enum Phase: Equatable {
        case loading
        case ready
        case failed(InlineFailure)
    }

    private(set) var items: [Item] = []
    private(set) var phase = Phase.loading
    private var requests = 0
    @ObservationIgnored private var rest: Task<Void, Never>?

    private struct Request<Key: Equatable>: Equatable {
        var number: Int
        /// `nil` while Syncthing isn't running and there is nobody to ask.
        var key: Key?
    }

    /// Keeps the list current until the surrounding task is cancelled.
    /// - Parameter key: the part of the snapshot that the list depends on.
    func follow<Key: Equatable & Sendable>(_ model: AppModel, every interval: Duration, key: @escaping @MainActor @Sendable (SyncSnapshot) -> Key,
                                           load: (any SyncService) async throws -> [Item]) async {
        var latest: Request<Key>?
        // While this is busy or resting, changes are collected: the next round sees the latest state only.
        for await request in Observations({ @MainActor in Request(number: self.requests, key: model.snapshot.engine.isRunning ? key(model.snapshot) : nil) }) {
            guard request != latest else { continue }
            latest = request
            guard request.key != nil else { continue }
            do {
                let found = try await load(model.service)
                guard !Task.isCancelled else { return }
                items = found
                phase = .ready
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed(InlineFailure(error))
            }
            let rest = Task { _ = try? await Task.sleep(for: interval) }
            self.rest = rest
            await withTaskCancellationHandler { await rest.value } onCancel: { rest.cancel() }
        }
    }

    /// Asks again right away, after an error for example.
    func reload() {
        if case .failed = phase { phase = .loading }
        requests += 1
        rest?.cancel()
    }

    /// Takes an item out right away, ahead of the next answer from the service.
    func remove(_ id: Item.ID) { items.removeAll { $0.id == id } }
}
