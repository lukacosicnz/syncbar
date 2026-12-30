import SwiftUI
import SyncCore

/// A checkout can be discovered before it's eligible, or explicitly turned off by the user.
struct HandoffRepository: Identifiable {
    let path: String
    var status: GitHandoffStatus?
    var reason: String?

    var id: String { path }
    var isSkipped: Bool { status == nil && reason != nil }

    var title: String {
        switch status?.phase {
        case .checking: "Checking…"
        case .ready: "Ready"
        case .waiting: "Waiting"
        case .review: "Review"
        case .blocked: "Blocked"
        case nil: isSkipped ? "Skipped" : "Off"
        }
    }

    var tone: StatusTone {
        switch status?.phase {
        case .checking: .active
        case .ready: .good
        case .waiting: .neutral
        case .review, .blocked: .caution
        case nil: isSkipped ? .caution : .neutral
        }
    }

    func name(in folder: Folder) -> String { path.isEmpty ? folder.name : path }

    func matches(_ search: String, in folder: Folder) -> Bool {
        search.isEmpty || name(in: folder).localizedCaseInsensitiveContains(search)
            || status?.local?.branch.localizedCaseInsensitiveContains(search) == true
            || status?.remote?.branch.localizedCaseInsensitiveContains(search) == true
            || status?.reviews.contains(where: { $0.name.localizedCaseInsensitiveContains(search) }) == true
    }
}

extension HandoffGroup {
    var repositories: [HandoffRepository] {
        var rows = enrolled.map { HandoffRepository(path: $0.handoff.path, status: $0) }
        var known = Set(rows.map(\.path))
        for path in automation.excluded where known.insert(path).inserted {
            rows.append(HandoffRepository(path: path))
        }
        for (path, reason) in automation.skipped where known.insert(path).inserted {
            rows.append(HandoffRepository(path: path, reason: reason))
        }
        // Keep rows in place when a background check completes.
        return rows.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
}

enum RepositoryFilter: String, CaseIterable {
    case all = "All", review = "Review", blocked = "Blocked", skipped = "Skipped", waiting = "Waiting", ready = "Ready", off = "Off"

    func matches(_ item: HandoffRepository) -> Bool {
        switch self {
        case .all: true
        case .ready: item.status?.phase == .ready
        case .review: item.status?.phase == .review
        case .blocked: item.status?.phase == .blocked
        case .waiting: item.status?.phase == .checking || item.status?.phase == .waiting
        case .skipped: item.isSkipped
        case .off: item.status == nil && !item.isSkipped
        }
    }
}

struct HandoffRepositoryRow: View {
    let entry: HandoffRepository
    let folder: Folder
    let server: Server?
    let canCheck: Bool
    let showsCommit: Bool
    let enable: (GitHandoff) -> Void
    @Environment(AppModel.self) private var model
    @State private var expanded = false
    @State private var asksToDisable = false

    private var name: String { entry.name(in: folder) }
    private var activity: AppModel.Activity { .other("handoff-\(folder.id)-\(entry.id)") }
    private var busy: Bool { entry.status?.phase == .checking || model.isRunning(activity) }
    private var message: String {
        entry.status?.message ?? entry.reason ?? "Automatic setup skips this checkout. Enable Git Handoff here to include it again."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                            .font(.caption.bold()).foregroundStyle(.secondary).frame(width: 10)
                        Text(verbatim: name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)
                        if let revision = entry.status?.local {
                            Label { Text(verbatim: revision.branch) } icon: { Image(systemName: "arrow.triangle.branch") }
                                .font(.subheadline).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).frame(width: 122, alignment: .leading)
                                .help("This Mac · \(revision.branch)")
                            if showsCommit {
                                commitLabel(revision).font(.subheadline).foregroundStyle(.secondary)
                                    .frame(width: 72, alignment: .leading)
                            }
                        }
                        StatusLabel(text: entry.title, tone: entry.tone).fixedSize()
                            .frame(width: 82, alignment: .leading)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: [name, entry.status?.local?.branch].compactMap { $0 }.joined(separator: ", ")))
                .accessibilityValue(Text("\(entry.title), \(expanded ? "expanded" : "collapsed")"))
                .accessibilityHint(Text("Shows the status and actions for this checkout."))
                .help("\(name)\n\(message)")

                if let status = entry.status {
                    Button("Check Now", systemImage: "arrow.clockwise") { check(status.handoff) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(!canCheck || busy)
                        .accessibilityLabel("Check \(name) now")
                        .help("Check \(name) now and transfer pending Git changes if safe")
                        .frame(width: 20)
                } else {
                    Color.clear.frame(width: 20, height: 1)
                }
            }
            if expanded {
                VStack(alignment: .leading, spacing: 7) {
                    Text(verbatim: (folder.displayPath as NSString).appendingPathComponent(entry.path)).textSelection(.enabled)
                    Text(verbatim: message).foregroundStyle(.secondary).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let status = entry.status {
                        revision("This Mac", status.local)
                        revision(model.snapshot.server(status.handoff.serverID)?.name ?? "Server", status.remote)
                        ForEach(status.reviews) { review in
                            Divider()
                            BranchReviewRow(review: review, server: model.snapshot.server(status.handoff.serverID)?.name ?? "Server",
                                            repository: name, canUpdate: canCheck && !busy) { approved, destination in
                                Task {
                                    await model.perform(activity, failureTitle: "Couldn’t update the branch") {
                                        try await $0.resolveGitBranch(approved, updating: destination, in: status.handoff)
                                    }
                                }
                            }
                        }
                    }
                    HStack {
                        if busy {
                            ProgressView().controlSize(.small)
                        } else if let date = entry.status?.checkedAt {
                            AgoText(date: date, prefix: "Checked ").font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if let status = entry.status {
                            Button("Turn Off…") { asksToDisable = true }
                            Button("Check Now") { check(status.handoff) }.disabled(!canCheck)
                        } else if let server {
                            if entry.isSkipped { Button("Exclude…") { asksToDisable = true } }
                            Button(entry.isSkipped ? "Retry Setup…" : "Enable…") {
                                enable(GitHandoff(folderID: folder.id, serverID: server.id, path: entry.path))
                            }
                            .disabled(!canCheck)
                        }
                    }
                    .disabled(busy)
                }
                .padding(.leading, 18)
                .padding(.vertical, 4)
            }
        }
        .confirmationDialog(entry.isSkipped ? "Exclude “\(name)” from automatic setup?" : "Turn off Git Handoff for “\(name)”?",
                            isPresented: $asksToDisable, titleVisibility: .visible) {
            Button(entry.isSkipped ? "Exclude Repository" : "Turn Off Git Handoff") {
                guard let handoff = entry.status?.handoff ?? server.map({ GitHandoff(folderID: folder.id, serverID: $0.id, path: entry.path) }) else { return }
                Task { await model.perform(activity, failureTitle: "Couldn’t turn off Git Handoff") { try await $0.disableGitHandoff(handoff) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Automatic setup will skip this repository. The .git exclusions and local Git backups stay in place. Working files and deletions keep syncing.")
        }
    }

    private func check(_ handoff: GitHandoff) {
        Task { await model.perform(activity, failureTitle: "Couldn’t check Git Handoff") { try await $0.checkGitHandoff(handoff) } }
    }

    private func revision(_ device: String, _ revision: GitHandoffStatus.Revision?) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: device).lineLimit(1).truncationMode(.middle).help(device)
            Spacer(minLength: 0)
            if let revision {
                Text(verbatim: revision.branch).truncationMode(.middle).lineLimit(1).help(revision.branch)
                commitLabel(revision).fixedSize()
            } else {
                Text("Unavailable")
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder private func commitLabel(_ revision: GitHandoffStatus.Revision) -> some View {
        if revision.commit.isEmpty {
            Text("No commits").lineLimit(1)
        } else {
            Text(verbatim: String(revision.commit.prefix(8))).monospaced().help(revision.commit)
        }
    }
}

private struct BranchReviewRow: View {
    private struct Approval: Equatable {
        let review: GitBranchReview
        let destination: GitBranchReview.Destination
    }

    let review: GitBranchReview
    let server: String
    let repository: String
    let canUpdate: Bool
    let apply: (GitBranchReview, GitBranchReview.Destination) -> Void
    @State private var preview: Approval?

    private func destinationName(_ side: GitBranchReview.Destination) -> String { side == .mac ? "This Mac" : server }
    private func sourceName(updating side: GitBranchReview.Destination) -> String { side == .mac ? server : "This Mac" }

    private var destination: String { review.destination == .mac ? "This Mac" : server }
    private var source: String { review.destination == .mac ? server : "This Mac" }
    private var updateLabel: String { review.kind == .commit ? "Advance Branch" : "Replace Branch Tip" }
    private var detail: String {
        switch review.kind {
        case .commit:
            "Advance \(destination) by one commit. Keep the staging area and working files unchanged."
        case .divergent where review.destination != nil:
            "The histories diverged. \(destination) is still at the last shared commit. Review the new history on \(source) before replacing the old tip."
        case .divergent:
            "The histories diverged. Compare this branch on both devices and reconcile it in Git."
        case .rewound:
            "One device moved this branch back to an earlier commit. Compare the branch history and choose the intended commit in Git."
        case .occupied:
            "A linked worktree is using this branch on the receiving device. Finish that work and switch the worktree to another branch, then check again."
        case .collision:
            "The branch names clash. Rename one in Git, checking capitalization and names that start with another branch’s name and a slash."
        case .checkout:
            checkoutDetail
        }
    }

    private var checkoutDetail: String {
        let sameBranch = review.localBranch == review.remoteBranch
        if sameBranch, review.localTip == review.remoteTip {
            return "Choose which device’s staging area to keep. Working files stay untouched and SyncBar backs up the replaced index locally."
        }
        if sameBranch, review.destination == .mac {
            return "\(server) is ahead of This Mac. Use \(server) to fast-forward This Mac, or use This Mac to keep this copy. Working files stay untouched and SyncBar backs up the replaced Git state locally."
        }
        if sameBranch, review.destination == .server {
            return "This Mac is ahead of \(server). Use This Mac to fast-forward \(server), or use \(server) to keep the server’s copy. Working files stay untouched and SyncBar backs up the replaced Git state locally."
        }
        if sameBranch {
            return "Choose which device’s commit and staging to keep, or reconcile both in Git. Working files stay untouched and SyncBar backs up the replaced tip and index locally."
        }
        return "Choose which branch, commit and staging to keep. Working files stay untouched and SyncBar backs up the replaced HEAD, branch tip and index locally."
    }

    private func dialogTitle(_ approval: Approval) -> String {
        if approval.review.kind == .checkout {
            return "Use \(sourceName(updating: approval.destination)) for “\(repository)”?"
        }
        return "\(updateLabel) on \(destinationName(approval.destination))?"
    }

    private func dialogButton(_ approval: Approval) -> String {
        if approval.review.kind == .checkout {
            return "Use \(sourceName(updating: approval.destination))"
        }
        return updateLabel
    }

    private func dialogMessage(_ approval: Approval) -> String {
        let dest = destinationName(approval.destination)
        let src = sourceName(updating: approval.destination)
        let local = approval.review.localTip ?? ""
        let remote = approval.review.remoteTip ?? ""
        let old = approval.destination == .mac ? local : remote
        let new = approval.destination == .mac ? remote : local
        if approval.review.kind == .checkout {
            let localBranch = approval.review.localBranch ?? approval.review.name
            let remoteBranch = approval.review.remoteBranch ?? approval.review.name
            let oldBranch = approval.destination == .mac ? localBranch : remoteBranch
            let newBranch = approval.destination == .mac ? remoteBranch : localBranch
            if oldBranch != newBranch {
                return "\(repository)\n\nSwitch \(dest) from \(oldBranch) (\(old.prefix(12))) to \(newBranch) (\(new.prefix(12))) and match \(src)’s staging? SyncBar backs up the previous HEAD, branch tip and staging locally. Working files stay untouched."
            }
            if old == new {
                return "\(repository) · \(newBranch)\n\nReplace \(dest)’s staging area on \(old.prefix(12)) to match \(src)? SyncBar backs up the previous staging locally. Working files stay untouched."
            }
            return "\(repository) · \(newBranch)\n\nUpdate \(dest) from \(old.prefix(12)) to \(new.prefix(12)) and match \(src)’s staging? SyncBar backs up the previous tip and staging locally. Working files stay untouched."
        }
        return "\(repository) · \(approval.review.name)\n\nMove \(dest) from \(old.prefix(12)) to \(new.prefix(12)) on \(src)? SyncBar will back up the previous tip. Working files, staging and the source branch stay unchanged."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if review.kind != .checkout {
                Text(verbatim: review.name).fontWeight(.medium).textSelection(.enabled)
                HStack {
                    tip("This Mac", review.localTip)
                    Spacer()
                    tip(server, review.remoteTip)
                }
                .font(.subheadline)
            }
            Text(verbatim: detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            actions
                .onChange(of: review) { preview = nil }
                .confirmationDialog(preview.map(dialogTitle) ?? "",
                                    isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } }),
                                    titleVisibility: .visible, presenting: preview) { approved in
                    Button(dialogButton(approved), role: .destructive) { apply(approved.review, approved.destination) }
                    Button("Cancel", role: .cancel) {}
                } message: { approved in
                    Text(verbatim: dialogMessage(approved))
                }
        }
    }

    @ViewBuilder private var actions: some View {
        if review.kind == .checkout {
            HStack(spacing: 8) {
                if review.destination == .mac {
                    Button("Use \(server)…") { preview = Approval(review: review, destination: .mac) }
                        .buttonStyle(.borderedProminent)
                    Button("Use This Mac…") { preview = Approval(review: review, destination: .server) }
                } else if review.destination == .server {
                    Button("Use This Mac…") { preview = Approval(review: review, destination: .server) }
                        .buttonStyle(.borderedProminent)
                    Button("Use \(server)…") { preview = Approval(review: review, destination: .mac) }
                } else {
                    Button("Use This Mac…") { preview = Approval(review: review, destination: .server) }
                    Button("Use \(server)…") { preview = Approval(review: review, destination: .mac) }
                }
            }
            .disabled(!canUpdate)
        } else if let target = review.destination, review.localTip != nil, review.remoteTip != nil {
            Button("\(updateLabel)…") { preview = Approval(review: review, destination: target) }
                .disabled(!canUpdate)
        }
    }

    private func tip(_ device: String, _ commit: String?) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: device).lineLimit(1).truncationMode(.middle)
            Text(verbatim: commit.map { String($0.prefix(8)) } ?? "Missing")
                .monospaced().fixedSize().help(commit ?? "Branch missing").textSelection(.enabled)
        }
    }
}
