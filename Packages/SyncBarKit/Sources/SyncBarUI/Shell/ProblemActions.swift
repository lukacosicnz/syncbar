import AppKit
import SwiftUI
import SyncCore

/// The buttons that fix a problem, including the confirmation for those that change files. Used wherever
/// problems are shown, so every fix behaves the same everywhere.
struct ProblemActions: View {
    var problem: Problem
    /// Show at most this many; the first is the most useful one.
    var limit = 2
    /// One that would only lead to where this is.
    var omitting: ProblemAction?

    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router
    @State private var confirmation: ProblemConfirmation?

    var body: some View {
        let actions = Array(problem.actions.filter { $0 != omitting && isPossible($0) }.prefix(limit))
        HStack(spacing: 8) {
            ForEach(actions, id: \.self) { action in
                Button(action.label) {
                    if action.needsConfirmation { confirmation = ProblemConfirmation(action: action, problem: problem) }
                    else { Task { await run(action) } }
                }
            }
        }
        .disabled(isBusy)
        .confirmationDialog(confirmation?.title ?? "", isPresented: Binding { confirmation != nil } set: { if !$0 { confirmation = nil } }, presenting: confirmation) { confirmation in
            Button(confirmation.button, role: .destructive) { Task { await run(confirmation.action) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.message) }
    }

    private func isPossible(_ action: ProblemAction) -> Bool {
        if case .approveThisMac(let id) = action { model.snapshot.server(id)?.hasLogin == true } else { true }
    }

    private var isBusy: Bool {
        switch problem {
        case .folderFailed(let id, _, _, _), .filesFailed(let id, _, _, _), .unexpectedLocalChanges(let id, _, _), .unexpectedServerChanges(let id, _, _): model.isRunning(.folder(id))
        case .serverUnreachable(let id, _, _, _): model.isRunning(.server(id))
        case .itemsNotTaken(let folder, _, let server, _, _, _, _): model.isRunning(.folder(folder)) || model.isRunning(.server(server))
        case .restartNeeded, .transferStalled: model.isRunning(.engine)
        default: false
        }
    }

    private func run(_ action: ProblemAction) async {
        switch action {
        case .rescan(let id): await model.rescan(id)
        case .chooseLocation(let id):
            let name = model.snapshot.folder(id)?.name ?? "the folder"
            router.closePanel()
            guard let url = await FolderPicker.choose(prompt: "Use This Folder", message: "Choose where “\(name)” is now. Its contents are kept.") else { return }
            await model.perform(.folder(id), failureTitle: "Couldn’t change the location") { try await $0.moveFolder(id, to: url.path(percentEncoded: false)) }
        case .revealFolder(let id):
            guard let folder = model.snapshot.folder(id) else { return }
            router.closePanel()
            NSWorkspace.shared.activateFileViewerSelecting([folder.url])
        case .restoreMarker(let id): await model.perform(.folder(id), failureTitle: "Couldn’t continue syncing") { try await $0.restoreMarker(id) }
        case .revertLocalChanges(let id): await model.perform(.folder(id), failureTitle: "Couldn’t undo the changes") { try await $0.revertLocalChanges(id) }
        case .overrideServerChanges(let id): await model.perform(.folder(id), failureTitle: "Couldn’t replace the server’s changes") { try await $0.overrideServerChanges(id) }
        case .showFailedItems: router.openActivity(.failed)
        case .showRemainingItems: router.openActivity(.remaining)
        case .sendAgain(let id, let server): await model.perform(.folder(id), failureTitle: "Couldn’t send again") { try await $0.sendAgain(id, to: server) }
        case .editIgnorePatterns(let id): router.openSettings(.folders, .ignorePatterns(folderID: id))
        case .openFolderSettings(let id): router.openSettings(.folders, .folder(id))
        case .openServerSettings(let id): router.openSettings(.servers, .server(id))
        case .reconnect(let id): await model.perform(.server(id), failureTitle: "Couldn’t reconnect") { try await $0.reconnect(id) }
        case .approveThisMac(let id): await model.perform(.server(id), failureTitle: "Couldn’t approve this Mac") { try await $0.approveThisMac(on: id) }
        case .copyThisDeviceID:
            guard let id = model.snapshot.thisDevice?.id else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(id.rawValue, forType: .string)
        case .allowFullDiskAccess: router.openAccessHelp()
        case .allowLocalNetwork: Links.open(Links.localNetwork)
        case .manageStorage: Links.open(Links.storage)
        case .restartEngine: await model.restartEngine()
        }
    }
}
