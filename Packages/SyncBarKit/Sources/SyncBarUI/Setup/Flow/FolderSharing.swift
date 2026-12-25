import Observation
import SyncCore
import SyncthingKit

/// Folders that were being synced before a server was added, and which of them the new server should get too.
@Observable
final class FolderSharing {
    let serverID: DeviceID
    var selection: Set<String>
    /// Folders that have really been shared from here.
    private(set) var shared: Set<String> = []
    private(set) var failure: InlineFailure?
    private(set) var isWorking = false
    /// The server has got an encrypted copy of something.
    private(set) var hasEncrypted = false

    @ObservationIgnored private let model: AppModel

    init(model: AppModel, server: DeviceID) {
        self.model = model
        serverID = server
        selection = []
        selection = Set(candidates.map(\.id))
    }

    var server: Server? { model.snapshot.server(serverID) }
    /// What is chosen and still has to be shared.
    var waiting: [Folder] { candidates.filter { selection.contains($0.id) && !shared.contains($0.id) } }

    /// Everything the server doesn't have yet. An encrypted copy can't be passed on by a Mac that only holds
    /// one itself.
    var candidates: [Folder] {
        model.snapshot.folders.filter { (!$0.sharedWith.contains(serverID) || shared.contains($0.id)) && $0.direction != .receiveEncrypted }
    }

    static func hasCandidates(_ snapshot: SyncSnapshot, for server: DeviceID) -> Bool {
        snapshot.folders.contains { !$0.sharedWith.contains(server) && $0.direction != .receiveEncrypted }
    }

    func share() async -> Bool {
        isWorking = true
        failure = nil
        defer { isWorking = false }
        let isEncrypting = server?.isUntrusted == true
        for folder in waiting {
            var draft = FolderDraft(folder)
            draft.serverIDs.insert(serverID)
            let update = draft
            switch await model.attempt(.folder(folder.id), failureTitle: "“\(folder.name)” couldn’t be shared", { try await $0.updateFolder(update) }) {
            case .done:
                shared.insert(folder.id)
                if isEncrypting { hasEncrypted = true }
            case .cancelled: return false
            case .failed(let failure):
                self.failure = failure
                return false
            }
        }
        return true
    }
}
