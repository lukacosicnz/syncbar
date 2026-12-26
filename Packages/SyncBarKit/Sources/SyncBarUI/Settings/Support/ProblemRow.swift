import SwiftUI
import SyncCore
import SyncthingKit

/// A problem with its fixes, for the page of the folder or server it is about.
struct ProblemRow: View {
    var problem: Problem
    /// The page this is shown on. A fix that would only lead here is left out.
    var page: SettingsNavigator.Page

    var body: some View {
        NoticeRow(look: .symbol(symbol, tone), title: Text(problem.title), message: Text(problem.message)) {
            let here = problem.actions.first { $0.destination == page }
            if problem.actions.contains(where: { $0 != here }) { ProblemActions(problem: problem, omitting: here) }
        }
    }

    private var tone: StatusTone {
        switch problem.severity {
        case .critical: .critical
        case .warning: .caution
        case .info: .neutral
        }
    }
    private var symbol: String {
        switch problem.severity {
        case .critical: "exclamationmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "info.circle.fill"
        }
    }
}

extension ProblemAction {
    /// The page this action opens, if that is all it does.
    var destination: SettingsNavigator.Page? {
        switch self {
        case .openFolderSettings(let id): .folder(id)
        case .openServerSettings(let id): .server(id)
        default: nil
        }
    }
}

extension Problem {
    var folderID: String? {
        switch self {
        case .folderFailed(let id, _, _, _), .filesFailed(let id, _, _, _), .unexpectedLocalChanges(let id, _, _), .unexpectedServerChanges(let id, _, _),
             .folderNotShared(let id, _), .folderNotAccepted(let id, _, _, _), .folderPausedOnServer(let id, _, _, _, _), .itemsNotTaken(let id, _, _, _, _, _, _): id
        case .serverUnreachable, .serverUsesRelay, .transferStalled, .restartNeeded: nil
        }
    }

    var serverID: DeviceID? {
        switch self {
        case .serverUnreachable(let id, _, _, _), .serverUsesRelay(let id, _), .itemsNotTaken(_, _, let id, _, _, _, _): id
        default: nil
        }
    }
}
