import SwiftUI
import SyncCore
import SyncthingKit

/// Why a server leaves what it needs, and what can be done about it. If the app can log in there, the server itself
/// is asked.
struct StandstillRow: View {
    var problem: Problem
    var server: DeviceID
    var name: String

    @Environment(AppModel.self) private var model
    @State private var reasons: [String] = []
    @State private var causes: [FailedItem.Cause] = []

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StatusTone.caution.color).frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: problem.title)
                text.foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            // The items are right below.
            ProblemActions(problem: problem, omitting: .showRemainingItems)
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.vertical, 4)
        .task(id: problem.id) {
            guard let failed = try? await model.service.failedItems(on: server).filter({ $0.folderID == problem.folderID }) else { return }
            reasons = Array(NSOrderedSet(array: failed.map(\.reason))).compactMap { $0 as? String }
            causes = FailedItem.Cause.all(in: failed)
        }
    }

    private var text: Text {
        guard !reasons.isEmpty else { return Text(verbatim: problem.message) }
        let told = Text("On \(name): \(reasons.prefix(3).joined(separator: " "))")
        return if causes.contains(.diskFull) { Text("\(told) Syncing continues by itself when there’s space again.") }
            else if causes.contains(.noPermission) { Text("\(told) The user that runs Syncthing there may not write to this folder.") }
            else { told }
    }
}
