import Foundation
import Observation
import SyncCore
import SyncthingKit

/// The folder to start with: which one, under what name, and what to leave out.
@Observable
final class FolderChoice {
    /// A folder the server already has and would like to share with this Mac.
    struct Offer: Identifiable, Equatable {
        var request: IncomingRequest
        var folderID: String
        var name: String
        var server: DeviceID
        var serverName: String
        /// The server can't read it either, so its password is needed to get the files back.
        var isEncrypted: Bool
        /// Where it is on the server, as far as that's known.
        var location: String?
        var id: String { request.id }
    }

    /// On this Mac, without a trailing slash.
    private(set) var path: String?
    private(set) var offer: Offer?
    private(set) var findings: [FolderPathCheck.Finding] = []
    var name = ""
    var direction = Folder.Direction.both
    var presets: Set<IgnorePreset> = [.macOS]
    /// Servers it should not go to. Only of interest with more than one.
    var excludedServers: Set<DeviceID> = []
    /// Opens an encrypted folder that a server offers.
    var password = ""
    private(set) var failure: InlineFailure?
    private(set) var isAdding = false
    /// A folder of this Mac was added, and a server got an encrypted copy of it.
    private(set) var hasEncrypted = false

    /// What is on a server that this assistant has set up, whether it's offered or not.
    private var found: [Offer] = []

    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private var suggestedName = ""

    init(model: AppModel) { self.model = model }

    var offers: [Offer] {
        let offered = model.snapshot.requests.compactMap { Self.offer($0) }.filter { offer in !found.contains { $0.id == offer.id } }
        return offered + found.filter { model.snapshot.folder($0.folderID) == nil }
    }

    private static func offer(_ request: IncomingRequest, location: String? = nil) -> Offer? {
        guard case .folder(let id, let label, let server, let serverName, let isEncrypted) = request else { return nil }
        return Offer(request: request, folderID: id, name: label.isEmpty ? id : label, server: server, serverName: serverName, isEncrypted: isEncrypted, location: location)
    }

    /// Looks for folders on a server that was just set up. They may be from another Mac, or from an earlier setup.
    func look(on id: DeviceID) async {
        guard let folders = try? await model.service.folders(on: id, mayAsk: false), !Task.isCancelled, let server = model.snapshot.server(id) else { return }
        found = folders.compactMap { Self.offer($0.offer(from: server), location: $0.path) }
    }

    /// A folder has been picked and nothing speaks against it.
    var isSettled: Bool { path != nil && !findings.isBlocked }
    var needsPassword: Bool { offer?.isEncrypted == true }
    var canAdd: Bool { isSettled && !isAdding && (!needsPassword || !password.allSatisfy(\.isWhitespace)) }

    /// Servers that will get the folder.
    var servers: [Server] {
        if let offer { return model.snapshot.servers.filter { $0.id == offer.server } }
        return model.snapshot.servers.filter { !excludedServers.contains($0.id) }
    }

    func choose(_ url: URL) {
        let isRenamed = !name.isEmpty && name != suggestedName
        let chosen = (url.path(percentEncoded: false) as NSString).standardizingPath
        path = chosen
        findings = FolderPathCheck.evaluate(chosen, existing: model.snapshot.folders, former: offer == nil ? model.snapshot.formerFolderPaths : [], offers: offer == nil ? model.snapshot.requests : [])
        if let offer, !findings.isBlocked, FileManager.default.fileExists(atPath: chosen) { findings.insert(.exists(offeredBy: offer.serverName), at: 0) }
        failure = nil
        guard offer == nil, !isRenamed else { return }
        suggestedName = url.lastPathComponent
        name = suggestedName
    }

    /// Starts from a folder on the server. It goes back to where it was, or into the home folder, unless another place
    /// is chosen.
    func accept(_ offer: Offer) {
        self.offer = offer
        suggestedName = offer.name
        name = offer.name
        choose(URL(filePath: FolderPathCheck.suggestion(for: offer.name, former: model.snapshot.formerFolders[offer.folderID]), directoryHint: .isDirectory))
    }

    func clear() {
        path = nil
        offer = nil
        findings = []
        name = ""
        password = ""
        failure = nil
    }

    func add() async -> Bool {
        guard canAdd, let path else { return false }
        isAdding = true
        failure = nil
        defer { isAdding = false }

        let label = name.trimmingCharacters(in: .whitespaces)
        let patterns = IgnorePreset.allCases.filter(presets.contains).flatMap(\.patterns)
        let draft = FolderDraft(id: offer?.folderID, label: label.isEmpty ? suggestedName : label, path: path, direction: direction,
                                serverIDs: Set(servers.map(\.id)), ignorePatterns: patterns)
        let isEncrypting = offer == nil && servers.contains(where: \.isUntrusted)
        let offer = offer, password = password.trimmingCharacters(in: .whitespacesAndNewlines)
        let outcome = await model.attempt(.other("setup.folder"), failureTitle: "The folder couldn’t be added") { service in
            // An encrypted folder also changes how this Mac treats the server, which `accept` takes care of.
            if let offer, offer.isEncrypted { try await service.accept(offer.request, path: path, password: password) } else { try await service.addFolder(draft) }
        }
        switch outcome {
        case .done:
            hasEncrypted = isEncrypting
            return true
        case .cancelled: return false
        case .failed(let failure):
            self.failure = failure
            return false
        }
    }
}
