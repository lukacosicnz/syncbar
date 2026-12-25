import Observation
import ServerSetup
import SyncCore
import SyncthingKit

/// Connects a server: by setting it up over SSH, or by adding one where Syncthing already runs.
@Observable
final class ServerPairing {
    enum Method: Hashable { case ssh, manual }

    enum Phase: Equatable {
        case form
        case settingUp
        case failed(InlineFailure)
        /// Part of Syncthing's configuration. From here on the snapshot says how the connection is doing.
        case added(DeviceID)
    }

    enum IDCheck: Equatable {
        case empty
        case valid(DeviceID)
        case invalid(String)
    }

    var method = Method.ssh
    /// Somebody else has access to the machine, so it only gets encrypted copies.
    var isUntrusted = false

    // Over SSH
    var destination = ""
    var port = ""
    var directory = ServerPairing.defaultDirectory
    private(set) var hosts: [SSHHost] = []

    // By device ID
    var deviceIDText = ""
    var name = ""
    var address = ""
    private(set) var formFailure: InlineFailure?

    private(set) var phase = Phase.form
    /// The server is still being written into the configuration, which can fail. Nothing can be done with it before.
    private(set) var isSaving = false
    private(set) var progress = ServerSetupProgress()
    /// The raw output instead of the checklist.
    var isShowingLog = false
    /// What the setup found out about the server, including where it keeps new folders.
    private(set) var result: ServerSetupResult?
    /// Whether this window has put the server into the configuration. One that was there before stays there.
    private(set) var isNew = false
    /// The one this window was about before the form asked for another.
    private var previous: DeviceID?

    static let defaultDirectory = "~/Sync"
    /// Stands for a destination that hasn't been entered.
    static let placeholder = "user@server"

    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private var task: Task<Void, Never>?

    init(model: AppModel, showing server: DeviceID? = nil) {
        self.model = model
        if let server { phase = .added(server) }
    }

    func loadHosts() async { hosts = await model.service.sshHosts() }

    // MARK: Over SSH

    var target: SSHTarget? {
        guard var target = SSHTarget(parsing: destination) else { return nil }
        guard isPortValid else { return nil }
        if let number = Int(port) { target.port = number }
        return target
    }

    var isDestinationValid: Bool { destination.allSatisfy(\.isWhitespace) || SSHTarget(parsing: destination) != nil }
    var isPortValid: Bool { port.isEmpty || Int(port).map((1...65_535).contains) ?? false }

    /// `nil` until everything the setup needs is known, including this Mac's own ID.
    var request: ServerSetupRequest? {
        guard let target, let mac = model.snapshot.thisDevice else { return nil }
        let folder = directory.trimmingCharacters(in: .whitespaces)
        return ServerSetupRequest(target: target, macID: mac.id, macName: mac.name, baseDirectory: folder.isEmpty ? Self.defaultDirectory : folder, isUntrusted: isUntrusted)
    }

    /// For the commands to run by hand, which are worth a look before a server has been named.
    var commandsRequest: ServerSetupRequest? {
        guard let mac = model.snapshot.thisDevice else { return nil }
        return request ?? ServerSetupRequest(target: SSHTarget(destination: Self.placeholder), macID: mac.id, macName: mac.name, isUntrusted: isUntrusted)
    }

    func setUp() {
        guard task == nil, let request else { return }
        progress = ServerSetupProgress()
        result = nil
        phase = .settingUp
        task = Task {
            do {
                for try await event in await model.service.setUpServer(request) {
                    progress.apply(event)
                    if case .completed(let found) = event { result = found }
                }
                // Long enough to see the last step ticked off.
                if result != nil { try? await Task.sleep(for: .milliseconds(700)) }
                guard !Task.isCancelled else { return }
                task = nil
                if let result { await finish(result) } else { fail(InlineFailure(message: "The setup ended early.", suggestion: "Try again. The details may say why.")) }
            } catch {
                // Cancelling has already put the form back.
                guard !Task.isCancelled else { return }
                task = nil
                if error is CancellationError || error as? ServerSetupError == .cancelled { phase = .form } else { fail(InlineFailure(error)) }
            }
        }
    }

    /// Continues where the last attempt stopped. If only the last bit on this Mac failed, the server isn't
    /// touched again.
    func retry() {
        if let result { Task { await finish(result) } } else { setUp() }
    }

    func cancel() {
        task?.cancel()
        task = nil
        if phase == .settingUp { phase = .form }
    }

    private func fail(_ failure: InlineFailure) {
        progress.stop()
        phase = .failed(failure)
    }

    private func finish(_ result: ServerSetupResult) async {
        guard result.deviceID != model.snapshot.thisDevice?.id else {
            return fail(InlineFailure(message: "That’s this Mac.", suggestion: "Enter the address of the server you want to sync with."))
        }
        if let failure = await add(ServerDraft(id: result.deviceID, name: result.name, addresses: result.addresses, isUntrusted: isUntrusted)) { fail(failure) }
    }

    // MARK: By device ID

    var idCheck: IDCheck {
        do {
            let id = try DeviceID(parsing: deviceIDText)
            if id == model.snapshot.thisDevice?.id { return .invalid("That’s this Mac’s own ID. Enter the one from the server.") }
            if let known = model.snapshot.server(id) { return .invalid("“\(known.name)” already uses this ID.") }
            return .valid(id)
        } catch .empty {
            return .empty
        } catch {
            return .invalid(error.localizedDescription)
        }
    }

    var addresses: [String]? { ServerAddressInput.addresses(address) }
    var canAdd: Bool { if case .valid = idCheck { addresses != nil } else { false } }

    func addByID() async {
        guard case .valid(let id) = idCheck, let addresses else { return }
        formFailure = nil
        // Without a name, Syncthing takes over the one the server introduces itself with.
        let draft = ServerDraft(id: id, name: name.trimmingCharacters(in: .whitespaces), addresses: addresses, isUntrusted: isUntrusted)
        if let failure = await add(draft) {
            phase = .form
            formFailure = failure
        }
    }

    // MARK: Adding

    /// - Returns: what went wrong, if anything did.
    private func add(_ draft: ServerDraft) async -> InlineFailure? {
        // Setting up a server a second time repairs it. It is in the configuration already, with limits and a
        // name that somebody may have chosen, so only the way to reach it is brought up to date.
        let known = model.snapshot.server(draft.id)
        var repaired = known.map(ServerDraft.init)
        repaired?.addresses = draft.addresses
        // Somebody has just asked for this. "Stored normally" is what the form starts with, so that says nothing.
        if draft.isUntrusted {
            repaired?.isUntrusted = true
            repaired?.acceptsFoldersAutomatically = false
        }
        let update = repaired
        isNew = known == nil
        phase = .added(draft.id)
        isSaving = true
        defer { isSaving = false }
        let outcome = await model.attempt(.server(draft.id), failureTitle: known.map { "“\($0.name)” couldn’t be changed" } ?? "The server couldn’t be added to Syncthing") {
            if let update { try await $0.updateServer(update) } else { try await $0.addServer(draft) }
        }
        if case .failed(let failure) = outcome { return failure }
        return nil
    }

    /// Goes back to the form, which still has everything that was typed, and takes out a server that was only added here.
    func startOver() async {
        guard case .added(let id) = phase else { return }
        if isNew { guard await model.perform(.server(id), failureTitle: "The server couldn’t be removed", { try await $0.removeServer(id) }) else { return } }
        previous = isNew ? nil : id
        result = nil
        phase = .form
    }

    /// Whether there is a server to return to instead of adding another one.
    var canReturn: Bool { previous.flatMap(model.snapshot.server) != nil }
    func returnToPrevious() { if let previous { phase = .added(previous) } }

    func backToForm() {
        result = nil
        phase = .form
    }

    /// What to call the server while it is being set up.
    var workingName: String {
        if let result { return result.name }
        // The part people recognize the server by.
        return target?.destination.split(separator: "@").last.map(String.init) ?? ""
    }
}
