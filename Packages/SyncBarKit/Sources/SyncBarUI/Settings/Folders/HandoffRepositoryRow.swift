import AppKit
import SwiftUI
import SyncCore

/// A checkout can be discovered before it's eligible, or explicitly turned off by the user.
struct HandoffRepository: Identifiable {
    let path: String
    var status: GitHandoffStatus?
    var reason: String?
    var isUnindexed: Bool = false
    /// Nobody can do anything about it until the server is back.
    var isUnreachable = false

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
        case nil: isSkipped ? (isUnindexed ? .neutral : .caution) : .neutral
        }
    }

    var attentionRank: Int {
        switch status?.phase {
        case .blocked: 0
        case .review: 1
        case nil where isSkipped && !isUnindexed: 2
        default: 3
        }
    }

    var needsAttention: Bool { attentionRank < 3 && !isUnreachable }

    var summaryMessage: String {
        status?.message ?? reason ?? "Automatic setup skips this checkout. Enable Git Handoff here to include it again."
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
            rows.append(HandoffRepository(path: path, reason: reason, isUnindexed: automation.unindexed.contains(path)))
        }
        for index in rows.indices { rows[index].isUnreachable = missingServer != nil || rows[index].status?.isUnreachable == true }
        // Surface repositories needing attention first while keeping routine
        // Waiting / Checking / Ready rows in place when background checks finish.
        return rows.sorted {
            if $0.attentionRank != $1.attentionRank { return $0.attentionRank < $1.attentionRank }
            return $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
    }

    var attentionRepositories: [HandoffRepository] {
        repositories.filter(\.needsAttention)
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
    let detailWidth: CGFloat
    let enable: (GitHandoff) -> Void
    @Environment(AppModel.self) private var model
    @State private var expanded = false
    @State private var asksToDisable = false

    private var name: String { entry.name(in: folder) }
    private var activity: AppModel.Activity { .other("handoff-\(folder.id)-\(entry.id)") }
    private var busy: Bool { entry.status?.phase == .checking || model.isRunning(activity) }
    private var message: String { entry.summaryMessage }
    private var showsCommit: Bool { entry.needsAttention ? detailWidth >= 680 : detailWidth >= 575 }
    private var branchWidth: CGFloat { (entry.needsAttention && detailWidth < 560) ? 92 : 122 }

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
                                .lineLimit(1).truncationMode(.middle).frame(width: branchWidth, alignment: .leading)
                                .help("This Mac · \(revision.branch)")
                            if showsCommit {
                                commitLabel(revision).font(.subheadline).foregroundStyle(.secondary)
                                    .frame(width: 72, alignment: .leading)
                            }
                        }
                        StatusLabel(text: entry.title, tone: entry.tone).fixedSize()
                            .frame(width: entry.needsAttention ? nil : 82, alignment: .leading)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: [name, entry.status?.local?.branch].compactMap { $0 }.joined(separator: ", ")))
                .accessibilityValue(Text("\(entry.title), \(expanded ? "expanded" : "collapsed")"))
                .accessibilityHint(Text("Shows the status and actions for this checkout."))
                .help("\(name)\n\(message)")

                if entry.needsAttention {
                    CopyPromptButton(folderID: folder.id, path: entry.path)
                        .controlSize(.small)
                        .fixedSize()
                        .help("Copy full local and server Git context for \(name) to paste into an AI assistant.")
                }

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
                        Toggle(isOn: Binding { status.autoMerge } set: { enabled in
                            Task {
                                await model.perform(activity, failureTitle: "Couldn’t update automatic merging") {
                                    try await $0.setGitAutoMerge(status.handoff, enabled: enabled)
                                }
                            }
                        }) {
                            Text("Automatically merge independent commits")
                            Text("After five quiet minutes, SyncBar can merge commits to separate files on the same branch. Nothing can be staged, and the result must match both saved copies.")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .toggleStyle(.switch)
                        .disabled(busy)
                        .help("Keep both histories with an unsigned merge commit by SyncBar. Working files stay untouched. Nothing is pushed.")
                        ForEach(status.reviews) { review in
                            Divider()
                            BranchReviewRow(review: review, server: model.snapshot.server(status.handoff.serverID)?.name ?? "Server",
                                            repository: name, canUpdate: canCheck && !busy) { approved, destination, worktree in
                                Task {
                                    await model.perform(activity, failureTitle: "Couldn’t update the branch") {
                                        try await $0.resolveGitBranch(approved, updating: destination, worktree: worktree, in: status.handoff)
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
                        if !entry.needsAttention, !entry.isUnreachable, entry.status?.phase != .ready, entry.status != nil || entry.isSkipped {
                            CopyPromptButton(folderID: folder.id, path: entry.path)
                                .help("Copy full local and server Git context for this repository to paste into an AI assistant.")
                        }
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
        var worktree: GitWorktreeResolution = .none
    }

    let review: GitBranchReview
    let server: String
    let repository: String
    let canUpdate: Bool
    let apply: (GitBranchReview, GitBranchReview.Destination, GitWorktreeResolution) -> Void
    @State private var preview: Approval?

    private func destinationName(_ side: GitBranchReview.Destination) -> String { side == .mac ? "This Mac" : server }
    private func sourceName(updating side: GitBranchReview.Destination) -> String { side == .mac ? server : "This Mac" }

    private var destination: String { review.destination == .mac ? "This Mac" : server }
    private var source: String { review.destination == .mac ? server : "This Mac" }
    private var updateLabel: String { review.kind == .commit ? "Advance Branch" : "Replace Branch Tip" }

    private func worktreePath(on side: GitBranchReview.Destination) -> String? {
        let path = review.worktree(on: side)?.path ?? (side == .mac ? review.localOccupiedWorktree : review.remoteOccupiedWorktree)
        return path.flatMap { $0.isEmpty ? nil : $0 }
    }

    private func worktreeNotice(on side: GitBranchReview.Destination) -> String? {
        guard !review.canUpdateDirectly(on: side) else { return nil }
        let device = destinationName(side)
        let loc = worktreePath(on: side).map { " at \($0)" } ?? ""
        switch review.worktree(on: side)?.state {
        case .clean:
            return "A clean linked worktree on \(device)\(loc) holds this branch."
        case .dirty:
            return "The linked worktree on \(device)\(loc) has uncommitted changes. Commit, stash or discard them there before updating this branch."
        case .locked:
            return "The linked worktree on \(device)\(loc) is locked in Git. Unlock it there before updating this branch."
        case .unborn:
            return "An unborn linked worktree on \(device)\(loc) uses this branch name."
        case .prunable:
            return "A missing linked worktree registration on \(device)\(loc) still points to this branch. Prune it with git worktree prune, then check again."
        case .invalid, nil:
            return "A linked worktree on \(device)\(loc) prevents updating \(device) directly."
        }
    }

    private var mergeStatusNote: String? {
        switch review.mergeStatus {
        case .ancestor:
            return "Its commits are already merged into an agreed branch."
        case .patchMerged:
            return "Its changes are already integrated into an agreed branch (squash- or rebase-merged)."
        case .unmerged:
            return nil
        }
    }

    private var partialOccupationNotice: String? {
        guard !review.canUpdateMac || !review.canUpdateServer else { return nil }
        var parts: [String] = []
        if !review.canUpdateMac, let notice = worktreeNotice(on: .mac) {
            if review.canDetachWorktree(on: .mac) {
                parts.append("\(notice) You can detach its HEAD below without touching working files.")
            } else {
                parts.append(notice)
            }
        }
        if !review.canUpdateServer, let notice = worktreeNotice(on: .server) {
            if review.canDetachWorktree(on: .server) {
                parts.append("\(notice) You can detach its HEAD below without touching working files.")
            } else {
                parts.append(notice)
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private var detail: String {
        switch review.kind {
        case .commit:
            return "Advance \(destination) by one commit. Keep the staging area and working files unchanged."
        case .divergent where review.destination != nil:
            if let target = review.destination, !review.canUpdateDirectly(on: target), let notice = worktreeNotice(on: target) {
                let tail = review.canDetachWorktree(on: target)
                    ? " Detach its HEAD below to replace the old tip without touching working files."
                    : ""
                return "The histories diverged. \(destination) is still at the last shared commit. \(notice)\(tail)"
            }
            return "The histories diverged. \(destination) is still at the last shared commit. Review the new history on \(source) before replacing the old tip."
        case .divergent:
            if let notice = partialOccupationNotice {
                return "Both devices moved this branch independently. \(notice)"
            }
            return "Both devices moved this branch independently. Choose which commit to keep below, or reconcile them in Git. Working files stay untouched and SyncBar backs up the replaced tip locally."
        case .rewound:
            if let notice = partialOccupationNotice {
                return "One device moved this branch back to an earlier commit. \(notice)"
            }
            return "One device moved this branch back to an earlier commit. Choose which commit to keep below. Working files stay untouched and SyncBar backs up the replaced tip locally."
        case .deleted:
            guard let survivor = review.destination else {
                return "This branch exists on only one device. Compare both repositories before continuing."
            }
            let missing: GitBranchReview.Destination = survivor == .mac ? .server : .mac
            let survivorName = destinationName(survivor)
            let deletedOn = sourceName(updating: survivor)
            let survivorFree = review.canUpdateDirectly(on: survivor)
            let survivorCanDetach = review.canDetachWorktree(on: survivor)
            let missingFree = review.canUpdateDirectly(on: missing)
            let mergeClause = mergeStatusNote.map { " \($0)" } ?? ""
            if !survivorFree {
                let notice = worktreeNotice(on: survivor) ?? ""
                if survivorCanDetach {
                    let restoreClause = missingFree ? ", or restore the branch on \(deletedOn)" : ""
                    return "This branch was deleted on \(deletedOn).\(mergeClause) \(notice) Detach its HEAD (working files stay untouched) or remove the clean worktree to delete it on \(survivorName)\(restoreClause)."
                }
                let restoreClause = missingFree ? " You can still restore the branch on \(deletedOn) below." : ""
                return "This branch was deleted on \(deletedOn).\(mergeClause) \(notice)\(restoreClause)"
            }
            if !missingFree {
                let notice = worktreeNotice(on: missing) ?? ""
                return "This branch was deleted on \(deletedOn).\(mergeClause) \(notice) You can delete it on \(survivorName) below (SyncBar saves a local backup ref)."
            }
            return "This branch was deleted on \(deletedOn). \(survivorName) is still at the last shared commit.\(mergeClause) Delete it on \(survivorName) (SyncBar saves a local backup ref) or restore it on \(deletedOn)."
        case .occupied:
            if let target = review.destination, review.canDetachWorktree(on: target) {
                let notice = worktreeNotice(on: target) ?? ""
                return "\(notice) Detach its HEAD below to update \(destinationName(target)) without touching working files."
            }
            let mergeClause = mergeStatusNote.map { "\($0) " } ?? ""
            if let localNotice = worktreeNotice(on: .mac), let remoteNotice = worktreeNotice(on: .server) {
                return "\(mergeClause)\(localNotice) \(remoteNotice)"
            }
            if let localNotice = worktreeNotice(on: .mac) {
                return "\(mergeClause)\(localNotice)"
            }
            if let remoteNotice = worktreeNotice(on: .server) {
                return "\(mergeClause)\(remoteNotice)"
            }
            return "A linked worktree is using this branch on the receiving device. Finish that work and switch the worktree to another branch, then check again."
        case .collision:
            return "The branch names clash. Rename one in Git, checking capitalization and names that start with another branch’s name and a slash."
        case .checkout:
            return checkoutDetail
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
        let dest = destinationName(approval.destination)
        switch approval.worktree {
        case .remove:
            return "Remove worktree and delete “\(approval.review.name)” on \(dest)?"
        case .detach:
            if approval.review.kind == .deleted, approval.destination == approval.review.destination {
                return "Detach worktree and delete “\(approval.review.name)” on \(dest)?"
            }
            return "Detach worktree and update “\(approval.review.name)” on \(dest)?"
        case .none:
            break
        }
        switch approval.review.kind {
        case .checkout:
            return "Use \(sourceName(updating: approval.destination)) for “\(repository)”?"
        case .deleted:
            if approval.destination == approval.review.destination {
                return "Delete “\(approval.review.name)” on \(dest)?"
            }
            return "Restore “\(approval.review.name)” on \(dest)?"
        case .rewound:
            return "Use \(sourceName(updating: approval.destination)) for “\(approval.review.name)”?"
        case .divergent where approval.review.destination == nil:
            return "Use \(sourceName(updating: approval.destination)) for “\(approval.review.name)”?"
        default:
            return "\(updateLabel) on \(dest)?"
        }
    }

    private func dialogButton(_ approval: Approval) -> String {
        switch approval.worktree {
        case .remove:
            return "Remove Worktree & Delete"
        case .detach:
            if approval.review.kind == .deleted, approval.destination == approval.review.destination {
                return "Detach & Delete"
            }
            return "Detach & Update"
        case .none:
            break
        }
        switch approval.review.kind {
        case .checkout, .rewound:
            return "Use \(sourceName(updating: approval.destination))"
        case .divergent where approval.review.destination == nil:
            return "Use \(sourceName(updating: approval.destination))"
        case .deleted:
            return approval.destination == approval.review.destination ? "Delete Branch" : "Restore Branch"
        default:
            return updateLabel
        }
    }

    private func dialogMessage(_ approval: Approval) -> String {
        let dest = destinationName(approval.destination)
        let src = sourceName(updating: approval.destination)
        let local = approval.review.localTip ?? ""
        let remote = approval.review.remoteTip ?? ""
        let old = approval.destination == .mac ? local : remote
        let new = approval.destination == .mac ? remote : local
        let wtLoc = worktreePath(on: approval.destination).map { " at \($0)" } ?? ""
        if approval.worktree == .remove {
            return "\(repository) · \(approval.review.name)\n\nRemove the clean linked worktree\(wtLoc) and delete “\(approval.review.name)” (\(old.prefix(12))) on \(dest)? SyncBar saves a local backup ref first. Git will also remove gitignored files inside that worktree folder (such as build outputs or local .env files)."
        }
        if approval.worktree == .detach {
            if approval.review.kind == .deleted, approval.destination == approval.review.destination {
                return "\(repository) · \(approval.review.name)\n\nDetach HEAD in the clean linked worktree\(wtLoc) at \(old.prefix(12)) and delete “\(approval.review.name)” on \(dest)? SyncBar saves a local backup ref first. Working files and staging stay untouched."
            }
            return "\(repository) · \(approval.review.name)\n\nDetach HEAD in the clean linked worktree\(wtLoc) at \(old.prefix(12)) and move “\(approval.review.name)” to \(new.prefix(12)) on \(dest)? SyncBar backs up the previous tip locally. Working files and staging stay untouched."
        }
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
        if approval.review.kind == .deleted {
            if approval.destination == approval.review.destination {
                return "\(repository) · \(approval.review.name)\n\nDelete “\(approval.review.name)” (\(old.prefix(12))) on \(dest)? SyncBar will save a local backup ref first. Working files and staging stay unchanged."
            }
            return "\(repository) · \(approval.review.name)\n\nCreate “\(approval.review.name)” at \(new.prefix(12)) on \(dest) from \(src)? Working files and staging stay unchanged."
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
                    let isRestore = approved.review.kind == .deleted && approved.destination != approved.review.destination
                    let isSafeAdvance = approved.review.kind == .occupied && approved.worktree == .detach
                    Button(dialogButton(approved), role: (isRestore || isSafeAdvance) ? nil : .destructive) {
                        apply(approved.review, approved.destination, approved.worktree)
                    }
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
        } else if review.kind == .deleted, let survivor = review.destination {
            let missing: GitBranchReview.Destination = survivor == .mac ? .server : .mac
            let canDeleteDirect = review.canUpdateDirectly(on: survivor)
            let canDetachDelete = review.canDetachWorktree(on: survivor)
            let canRemoveDelete = review.canRemoveWorktree(on: survivor)
            let canRestore = review.canUpdateDirectly(on: missing)
            if canDeleteDirect || canDetachDelete || canRestore {
                HStack(spacing: 8) {
                    if canDeleteDirect {
                        Button("Delete on \(destinationName(survivor))…") { preview = Approval(review: review, destination: survivor) }
                            .buttonStyle(.borderedProminent)
                    } else if canDetachDelete {
                        Button("Detach & Delete…") { preview = Approval(review: review, destination: survivor, worktree: .detach) }
                            .buttonStyle(.borderedProminent)
                        if canRemoveDelete {
                            Button("Remove Worktree & Delete…") { preview = Approval(review: review, destination: survivor, worktree: .remove) }
                        }
                    }
                    if canRestore {
                        Button("Restore on \(destinationName(missing))…") { preview = Approval(review: review, destination: missing) }
                    }
                }
                .disabled(!canUpdate)
            }
        } else if review.kind == .occupied, let target = review.destination, review.canDetachWorktree(on: target) {
            Button("Detach Worktree & Update \(destinationName(target))…") {
                preview = Approval(review: review, destination: target, worktree: .detach)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canUpdate)
        } else if (review.kind == .rewound || (review.kind == .divergent && review.destination == nil)),
                  review.localTip != nil, review.remoteTip != nil,
                  review.canUpdateMac || review.canUpdateServer || review.canDetachWorktree(on: .mac) || review.canDetachWorktree(on: .server) {
            HStack(spacing: 8) {
                if review.canUpdateServer {
                    Button("Use This Mac…") { preview = Approval(review: review, destination: .server) }
                } else if review.canDetachWorktree(on: .server) {
                    Button("Detach & Use This Mac…") { preview = Approval(review: review, destination: .server, worktree: .detach) }
                }
                if review.canUpdateMac {
                    Button("Use \(server)…") { preview = Approval(review: review, destination: .mac) }
                } else if review.canDetachWorktree(on: .mac) {
                    Button("Detach & Use \(server)…") { preview = Approval(review: review, destination: .mac, worktree: .detach) }
                }
            }
            .disabled(!canUpdate)
        } else if let target = review.destination, review.localTip != nil, review.remoteTip != nil {
            if review.canUpdateDirectly(on: target) {
                Button("\(updateLabel)…") { preview = Approval(review: review, destination: target) }
                    .disabled(!canUpdate)
            } else if review.canDetachWorktree(on: target) {
                Button("Detach & \(updateLabel)…") { preview = Approval(review: review, destination: target, worktree: .detach) }
                    .disabled(!canUpdate)
            }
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

/// Collects live local + server Git Handoff context when pressed and copies an AI-ready prompt.
struct CopyPromptButton: View {
    var title: String = "Copy Prompt"
    var folderID: String
    var path: String?
    @Environment(AppModel.self) private var model
    @State private var isCollecting = false
    @State private var didCopy = false

    var body: some View {
        Button(didCopy ? "Copied" : title, systemImage: didCopy ? "checkmark" : "document.on.document") {
            isCollecting = true
            let id = folderID
            let repoPath = path
            Task {
                let text = await model.service.gitHandoffAIPrompt(folderID: id, path: repoPath)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                isCollecting = false
                didCopy = true
            }
        }
        .contentTransition(.symbolEffect(.replace))
        .disabled(isCollecting)
        .task(id: didCopy) {
            guard didCopy else { return }
            try? await Task.sleep(for: .seconds(1.6))
            didCopy = false
        }
    }
}
