import SwiftUI
import SyncCore

/// Each share gets one row, even when it contains hundreds of checkouts.
struct GitHandoffList: View {
    var groups: [HandoffGroup]
    @Environment(WindowRouter.self) private var router

    var body: some View {
        PanelSection(title: "Git Handoff") {
            ForEach(groups) { group in
                let name = group.folder.name
                PanelRow(label: name, value: group.summary, action: { open(group) }) { _ in
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary).frame(width: 26)
                        Text(verbatim: name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        StatusLabel(text: group.summary, tone: group.tone)
                            .font(.subheadline).monospacedDigit().fixedSize()
                        Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.tertiary)
                    }
                } actions: {
                    Button("Git Handoff Settings…") { open(group) }
                }
                .help("\(name) · \(group.summary)\nReady covers all local branches. Open to check a repository before switching devices.")
            }
        } accessory: {
            Text("All local branches").font(.subheadline).foregroundStyle(.secondary)
                .help("Syncs local branches in both directions. Stashes, tags and remote-tracking branches stay local.")
        }
    }

    private func open(_ group: HandoffGroup) {
        router.openSettings(.folders, .gitHandoff(folderID: group.id))
    }
}

/// A skipped checkout isn't ready to switch. Only omit repositories explicitly turned off.
struct HandoffGroup: Identifiable {
    let folder: Folder
    let automation: GitHandoffAutomation
    let enrolled: [GitHandoffStatus]
    var id: String { folder.id }

    init(_ folder: Folder, snapshot: SyncSnapshot) {
        self.folder = folder
        automation = snapshot.gitAutomation[folder.id] ?? .init()
        enrolled = snapshot.gitHandoffs.filter { $0.handoff.folderID == folder.id }
    }

    var isVisible: Bool { !enrolled.isEmpty || automation.isEnabled || automation.isScanning }
    var ready: Int { enrolled.count { $0.phase == .ready } }
    var blocked: Int { enrolled.count { $0.phase == .blocked } }
    var review: Int { enrolled.count { $0.phase == .review } }

    var summary: String {
        if automation.isScanning { return "Finding repositories…" }
        if enrolled.isEmpty {
            if !automation.skipped.isEmpty { return "\(automation.skipped.count) skipped" }
            return automation.isEnabled ? "None enrolled" : "Off"
        }
        let progress = "\(ready)/\(enrolled.count + automation.skipped.count) ready"
        if review > 0 || (blocked > 0 && !automation.skipped.isEmpty) {
            return "\(progress) · \(review + blocked + automation.skipped.count) need review"
        }
        if blocked > 0 { return "\(progress) · \(blocked) blocked" }
        if !automation.skipped.isEmpty { return "\(progress) · \(automation.skipped.count) skipped" }
        return progress
    }

    var tone: StatusTone {
        if automation.isScanning { return .active }
        if blocked > 0 || review > 0 || !automation.skipped.isEmpty { return .caution }
        if enrolled.isEmpty { return .neutral }
        if ready == enrolled.count { return .good }
        if enrolled.contains(where: { $0.phase == .checking }) { return .active }
        return .neutral
    }
}

extension GitHandoff {
    func location(in folder: String) -> String {
        path.isEmpty ? folder : "\(folder) › \(path)"
    }
}
