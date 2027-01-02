import AppKit
import SwiftUI
import SyncCore

/// Each share gets one row, even when it contains hundreds of checkouts.
struct GitHandoffList: View {
    var groups: [HandoffGroup]
    @Environment(AppModel.self) private var model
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
                    if group.outstandingCount > 0 {
                        Button("Copy Prompt") { copyPrompt(for: group) }
                    }
                    Button("Git Handoff Settings…") { open(group) }
                }
                .help("\(name) · \(group.summary)\nReady covers all local branches. Open to check a repository before switching devices.")

                let attention = group.attentionRepositories
                if !attention.isEmpty {
                    Divider()
                        .opacity(0.45)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                    ForEach(attention) { entry in
                        HandoffAttentionPanelRow(entry: entry, folder: group.folder) { open(group) }
                    }
                }
            }
        } accessory: {
            Text("All local branches").font(.subheadline).foregroundStyle(.secondary)
                .help("Syncs local branches in both directions. Stashes, tags and remote-tracking branches stay local.")
        }
    }

    private func open(_ group: HandoffGroup) {
        router.openSettings(.folders, .gitHandoff(folderID: group.id))
    }

    private func copyPrompt(for group: HandoffGroup) {
        let id = group.id
        Task {
            let text = await model.service.gitHandoffAIPrompt(folderID: id, path: nil)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }
}

private struct HandoffAttentionPanelRow: View {
    let entry: HandoffRepository
    let folder: Folder
    let open: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(PanelPresentation.self) private var presentation: PanelPresentation?
    @State private var isHovered = false

    private var name: String { entry.name(in: folder) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius - 4, style: .continuous)
        HStack(spacing: 8) {
            Button(action: open) {
                HStack(spacing: 10) {
                    Circle().fill(entry.tone.color).frame(width: 7, height: 7)
                        .frame(width: 26)
                        .accessibilityHidden(true)
                    Text(verbatim: name)
                        .font(.subheadline)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityValue(Text(verbatim: entry.title))
            .help("\(name) · \(entry.title)\n\(entry.summaryMessage)")

            CopyPromptButton(folderID: folder.id, path: entry.path)
                .controlSize(.small)
                .buttonBorderShape(.capsule)
                .fixedSize()
                .help("Copy full local and server Git context for \(name) to paste into an AI assistant.")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(isHovered ? 0.07 : 0), in: shape)
        .onHover { isHovered = $0 }
        .onChange(of: presentation?.isShown) { isHovered = false }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .contextMenu {
            Button("Copy Prompt") {
                let id = folder.id
                let repoPath = entry.path
                Task {
                    let text = await model.service.gitHandoffAIPrompt(folderID: id, path: repoPath)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            }
            Button("Git Handoff Settings…", action: open)
        }
    }
}

/// A skipped checkout isn't ready to switch. Only omit repositories explicitly turned off.
struct HandoffGroup: Identifiable {
    let folder: Folder
    let automation: GitHandoffAutomation
    let enrolled: [GitHandoffStatus]
    /// The server nothing can be checked or resolved without, while it's away.
    let missingServer: String?
    var id: String { folder.id }

    init(_ folder: Folder, snapshot: SyncSnapshot) {
        self.folder = folder
        automation = snapshot.gitAutomation[folder.id] ?? .init()
        enrolled = snapshot.gitHandoffs.filter { $0.handoff.folderID == folder.id }
        let server = (enrolled.first?.handoff.serverID ?? folder.sharedWith.first).flatMap(snapshot.server)
        // SSH can fail well before Syncthing notices that the server is gone.
        let isMissing = server.map { !$0.isConnected && !$0.isPaused } == true || (!enrolled.isEmpty && enrolled.allSatisfy(\.isUnreachable))
        missingServer = isMissing ? server?.name ?? "the server" : nil
    }

    var isVisible: Bool { !enrolled.isEmpty || automation.isEnabled || automation.isScanning }
    var ready: Int { enrolled.count { $0.phase == .ready } }
    var blocked: Int { enrolled.count { $0.phase == .blocked } }
    var review: Int { enrolled.count { $0.phase == .review } }
    var waiting: Int { enrolled.count { $0.phase == .waiting } }
    /// Repositories excluded by Syncthing ignore rules stay visible in the Skipped filter
    /// without permanently degrading the folder's ready ratio or status tone.
    var actionableSkippedCount: Int {
        automation.skipped.keys.count { !automation.unindexed.contains($0) }
    }
    var attentionCount: Int { missingServer == nil ? blocked + review + actionableSkippedCount : 0 }
    var outstandingCount: Int { missingServer == nil ? attentionCount + waiting : 0 }

    var summary: String {
        if let missingServer { return "Waiting for \(missingServer)" }
        if automation.isScanning { return "Finding repositories…" }
        if enrolled.isEmpty {
            if actionableSkippedCount > 0 { return "\(actionableSkippedCount) skipped" }
            return automation.isEnabled ? "None enrolled" : "Off"
        }
        let progress = "\(ready)/\(enrolled.count + actionableSkippedCount) ready"
        if review > 0 || (blocked > 0 && actionableSkippedCount > 0) {
            return "\(progress) · \(review + blocked + actionableSkippedCount) need review"
        }
        if blocked > 0 { return "\(progress) · \(blocked) blocked" }
        if actionableSkippedCount > 0 { return "\(progress) · \(actionableSkippedCount) skipped" }
        return progress
    }

    var tone: StatusTone {
        if missingServer != nil { return .neutral }
        if automation.isScanning { return .active }
        if blocked > 0 || review > 0 || actionableSkippedCount > 0 { return .caution }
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
