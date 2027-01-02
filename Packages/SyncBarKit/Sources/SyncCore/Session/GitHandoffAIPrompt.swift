import Foundation
import ServerSetup
import SyncthingKit

/// Builds a self-contained prompt containing SyncBar's local and remote Git Handoff state
/// so the user can hand outstanding issues to an AI coding assistant and resolve them together.
struct GitHandoffAIPrompt: Sendable {
    struct Entry: Sendable {
        let path: String
        let localPath: String
        let remotePath: String?
        let status: GitHandoffStatus?
        let record: GitHandoffRecord?
        let skippedReason: String?
        let isUnindexed: Bool

        var attentionRank: Int {
            switch status?.phase {
            case .blocked: 0
            case .review: 1
            case .waiting: 2
            case nil where skippedReason != nil && !isUnindexed: 3
            case nil where skippedReason != nil: 4
            default: 5
            }
        }
    }

    struct Context: Sendable {
        let folderName: String
        let folderID: String
        let folderState: String
        let failedItems: Int
        let neededBytes: Int64
        let localRoot: String
        let serverName: String
        let sshTarget: SSHTarget?
        let remoteRoot: String?
        let ignorePatterns: [String]
        let includeFiles: [String]
        let automationMessage: String?
        let entries: [Entry]
    }

    static func build(_ context: Context, singleRepository: Bool) -> String {
        let ssh = context.sshTarget.map(Self.sshCommand) ?? "<SSH target not configured>"
        var lines: [String] = []

        if singleRepository, let only = context.entries.first {
            let label = only.path.isEmpty ? context.folderName : only.path
            lines.append("Help me resolve this SyncBar Git Handoff issue for `\(label)` between This Mac and \(context.serverName).")
        } else {
            let count = context.entries.count
            let noun = count == 1 ? "1 outstanding SyncBar Git Handoff issue" : "\(count) outstanding SyncBar Git Handoff issues"
            lines.append("Help me resolve \(noun) in folder `\(context.folderName)` between This Mac and \(context.serverName).")
        }

        lines += [
            "",
            "How SyncBar works here:",
            "- Syncthing syncs working files between both devices; `.git` directories are excluded from Syncthing.",
            "- SyncBar Git Handoff mirrors local branches, commits, and staged changes over SSH without touching working files, and saves local recovery backups in `refs/syncbar/backups/` and `.git/syncbar-backups/`.",
            "- Never run history-changing or working-tree-modifying commands before confirming with me; if a repair could change working files, remind me (or pause Syncthing) first.",
            "",
            "What I want you to do:",
            "1. Inspect the affected \(singleRepository ? "repository" : "repositories") read-only on both This Mac and \(context.serverName) (`git status`, `git log`, `git branch -vv`, `git worktree list`, and Syncthing ignore rules if saved files differ) to verify the exact current state.",
            "2. Explain in plain English what happened and why SyncBar couldn’t resolve it automatically.",
            "3. Recommend the safest fix (plus any real alternatives and trade-offs) and ask me to confirm before making any destructive or history-changing changes (removing a linked worktree, deleting an unmerged branch, resetting a branch/index, or editing ignore files).",
            "4. Once I confirm, run the approved fix cleanly in one step and verify both devices match so SyncBar returns to Ready.",
            "",
            "## Environment",
            "- Folder: `\(context.folderName)` (Syncthing ID: `\(context.folderID)`, state: `\(context.folderState)`, failed items: \(context.failedItems), pending bytes: \(context.neededBytes))",
            "- This Mac root: `\(context.localRoot)`",
            "- Server: `\(context.serverName)` (SSH: `\(ssh)`)",
        ]
        if let remoteRoot = context.remoteRoot {
            lines.append("- Server root: `\(remoteRoot)`")
        }
        if let automationMessage = context.automationMessage, !automationMessage.isEmpty {
            lines.append("- Folder Git Handoff notice: \(automationMessage)")
        }

        let needsIgnoreContext = context.entries.contains { entry in
            entry.status?.phase == .waiting || entry.skippedReason != nil ||
                entry.status?.message.localizedCaseInsensitiveContains("saved files differ") == true ||
                entry.status?.message.localizedCaseInsensitiveContains("ignore") == true ||
                entry.status?.message.localizedCaseInsensitiveContains("indexed") == true
        }
        if !context.ignorePatterns.isEmpty || !context.includeFiles.isEmpty {
            let stignorePath = joinPath(context.localRoot, ".stignore")
            lines.append("- Syncthing ignore file: `\(stignorePath)`")
            if !context.includeFiles.isEmpty {
                let included = context.includeFiles.sorted().map { "`\(joinPath(context.localRoot, $0))`" }.joined(separator: ", ")
                lines.append("- Included ignore files: \(included)")
            }
            if needsIgnoreContext {
                let activePatterns = context.ignorePatterns
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && !$0.hasPrefix("//") }
                if !activePatterns.isEmpty {
                    lines.append("- Active `.stignore` lines: " + activePatterns.prefix(40).map { "`\($0)`" }.joined(separator: ", "))
                }
            }
        }

        if context.entries.isEmpty {
            lines += [
                "",
                "## Status",
                "No non-Ready Git Handoff repositories were reported in `\(context.folderName)` at the moment this prompt was copied.",
            ]
            return lines.joined(separator: "\n")
        }

        lines += ["", singleRepository ? "## Repository" : "## Outstanding Repositories (\(context.entries.count))"]

        for entry in context.entries {
            let displayName = entry.path.isEmpty ? context.folderName : entry.path
            let phaseText = Self.phaseLabel(entry)
            lines += [
                "",
                "### `\(displayName)` — \(phaseText)",
                "- Local path: `\(entry.localPath)`",
            ]
            if let remotePath = entry.remotePath {
                lines.append("- Server path: `\(remotePath)` (via `\(ssh)`)")
            }
            if let message = entry.status?.message ?? entry.skippedReason, !message.isEmpty {
                lines.append("- SyncBar message: \(message)")
            }
            if let status = entry.status {
                lines.append("- Active checkout on This Mac: \(formatRevision(status.local))")
                lines.append("- Active checkout on \(context.serverName): \(formatRevision(status.remote))")
                if let record = entry.record {
                    let base = record.baseline
                    lines.append("- SyncBar saved baseline: `\(base.revision.branch)` @ `\(shortSHA(base.revision.commit))` (index `\(base.index.prefix(12))`)")
                    lines.append("- Auto-merge independent commits: \(record.autoMerge ? "on" : "off")")
                    if let delivery = record.delivery {
                        let direction = delivery.fromMac ? "This Mac → \(context.serverName)" : "\(context.serverName) → This Mac"
                        lines.append("- Pending staging delivery receipt: `\(delivery.id)` (\(direction), staged `\(delivery.staged.revision.branch)` @ `\(shortSHA(delivery.staged.revision.commit))`, index `\(delivery.staged.index.prefix(12))`)")
                    }
                    if let merge = record.pendingMerge {
                        lines.append("- Pending automatic merge journal: `\(merge.result.git.revision.branch)` @ `\(shortSHA(merge.result.git.revision.commit))`")
                    }
                }
                if !status.submodules.isEmpty {
                    lines.append("- Submodules: " + status.submodules.map { "`\($0)`" }.joined(separator: ", "))
                }
                if !status.reviews.isEmpty {
                    lines.append("- Items needing review (\(status.reviews.count)):")
                    for review in status.reviews {
                        lines.append(contentsOf: formatReview(review, record: entry.record, serverName: context.serverName))
                    }
                }
            } else if entry.isUnindexed {
                lines.append("- Note: Directory is not indexed by Syncthing on both devices (likely excluded by ignore rules).")
            }
        }

        return lines.joined(separator: "\n")
    }

    static func sshCommand(_ target: SSHTarget) -> String {
        if let port = target.port {
            return "ssh -p \(port) \(target.destination)"
        }
        return "ssh \(target.destination)"
    }

    static func joinPath(_ root: String, _ relative: String) -> String {
        guard !relative.isEmpty else { return root }
        return root.hasSuffix("/") ? root + relative : root + "/" + relative
    }

    private static func phaseLabel(_ entry: Entry) -> String {
        switch entry.status?.phase {
        case .blocked: "Blocked"
        case .review: "Review"
        case .waiting: "Waiting"
        case .checking: "Checking"
        case .ready: "Ready"
        case nil: entry.skippedReason != nil ? (entry.isUnindexed ? "Skipped (Unindexed)" : "Skipped") : "Off"
        }
    }

    private static func formatRevision(_ revision: GitHandoffStatus.Revision?) -> String {
        guard let revision else { return "unavailable" }
        return revision.commit.isEmpty ? "`\(revision.branch)` (no commits)" : "`\(revision.branch)` @ `\(shortSHA(revision.commit))`"
    }

    private static func shortSHA(_ sha: String) -> String {
        sha.isEmpty ? "none" : String(sha.prefix(12))
    }

    private static func formatReview(_ review: GitBranchReview, record: GitHandoffRecord?, serverName: String) -> [String] {
        let kind: String = switch review.kind {
        case .commit: "commit advance"
        case .divergent: "divergent"
        case .rewound: "rewound"
        case .occupied: "occupied by linked worktree"
        case .collision: "branch name collision"
        case .checkout: "active checkout conflict"
        case .deleted: "deleted on one device"
        }
        var out = ["  - `\(review.name)` (\(kind))"]
        if review.kind == .checkout {
            let localBranch = review.localBranch ?? review.name
            let remoteBranch = review.remoteBranch ?? review.name
            out.append("    - This Mac: `\(localBranch)` @ `\(shortSHA(review.localTip ?? ""))` | \(serverName): `\(remoteBranch)` @ `\(shortSHA(review.remoteTip ?? ""))`")
            if let dest = review.destination {
                let recommended = dest == .mac ? "Use \(serverName) (fast-forward This Mac)" : "Use This Mac (fast-forward \(serverName))"
                out.append("    - SyncBar recommendation: \(recommended)")
            }
        } else {
            let macTip = review.localTip.map { "`\(shortSHA($0))`" } ?? "missing"
            let srvTip = review.remoteTip.map { "`\(shortSHA($0))`" } ?? "missing"
            let agreed = record?.agreedBranches?[review.name].map { "`\(shortSHA($0))`" } ?? "none"
            out.append("    - Tips: This Mac \(macTip) | \(serverName) \(srvTip) | last agreed \(agreed)")
            if review.kind == .deleted, let survivor = review.destination {
                let deletedOn = survivor == .mac ? serverName : "This Mac"
                let survivorName = survivor == .mac ? "This Mac" : serverName
                let mergeNote: String = switch review.mergeStatus {
                case .ancestor: "; already merged into an agreed branch"
                case .patchMerged: "; already integrated into an agreed branch (squash- or rebase-merged)"
                case .unmerged: ""
                }
                out.append("    - Deleted on \(deletedOn); still present on \(survivorName) at last agreed commit\(mergeNote)")
            }
        }
        if let localWT = review.localOccupiedWorktree, !localWT.isEmpty {
            let stateNote = review.localWorktree.map { " (\(worktreeStateLabel($0.state)))" } ?? ""
            out.append("    - Occupied linked worktree on This Mac: `\(localWT)`\(stateNote)")
        }
        if let remoteWT = review.remoteOccupiedWorktree, !remoteWT.isEmpty {
            let stateNote = review.remoteWorktree.map { " (\(worktreeStateLabel($0.state)))" } ?? ""
            out.append("    - Occupied linked worktree on \(serverName): `\(remoteWT)`\(stateNote)")
        }
        if !review.canUpdateMac || !review.canUpdateServer {
            let blockedSides = [
                review.canUpdateMac ? nil : "This Mac",
                review.canUpdateServer ? nil : serverName,
            ].compactMap(\.self).joined(separator: " and ")
            out.append("    - Direct ref update blocked on: \(blockedSides)")
        }
        return out
    }

    private static func worktreeStateLabel(_ state: GitOccupiedWorktree.State) -> String {
        switch state {
        case .clean: "clean"
        case .dirty: "dirty — uncommitted changes"
        case .locked: "locked"
        case .unborn: "unborn branch"
        case .prunable: "missing on disk"
        case .invalid: "unverified"
        }
    }
}

extension SyncSession {
    public func gitHandoffAIPrompt(folderID: String, path: String?) async -> String {
        let snapshot = makeSnapshot()
        let folder = snapshot.folder(folderID)
        let folderName = folder?.name ?? folderID
        let discovery = memory.gitDiscovery[folderID]
        let automation = snapshot.gitAutomation[folderID] ?? .init()
        let folderRecords = memory.gitHandoffs.filter { $0.handoff.folderID == folderID }
        let recordsByPath = Dictionary(uniqueKeysWithValues: folderRecords.map { ($0.handoff.path, $0) })
        let statuses = snapshot.gitHandoffs.filter { $0.handoff.folderID == folderID }
        let statusesByPath = Dictionary(uniqueKeysWithValues: statuses.map { ($0.handoff.path, $0) })

        let serverID = discovery?.serverID
            ?? folderRecords.first?.handoff.serverID
            ?? folder?.sharedWith.first
        let serverName = serverID.flatMap { snapshot.server($0)?.name } ?? "Server"
        let sshTarget = discovery?.access.target
            ?? folderRecords.first?.access.target
            ?? serverID.flatMap { memory.sshTargets[$0] }
        let localRoot = discovery?.access.localRoot
            ?? folderRecords.first?.access.localRoot
            ?? folder?.path
            ?? ""
        let remoteRoot = discovery?.access.remoteRoot
            ?? folderRecords.first?.access.remoteRoot

        var ignorePatterns: [String] = []
        var includeFiles = Array(gitIncludeFiles[folderID] ?? [])
        if let client = try? connected(), let ignores = try? await client.ignores(folderID) {
            ignorePatterns = ignores.ignore
            if includeFiles.isEmpty {
                includeFiles = Array(GitPathScope.includeTargets(in: ignores, localRoot: localRoot.isEmpty ? nil : localRoot))
            }
        }

        func makeEntry(for repoPath: String) -> GitHandoffAIPrompt.Entry {
            let record = recordsByPath[repoPath]
            let status = statusesByPath[repoPath]
            let baseLocal = record?.access.localRoot ?? localRoot
            let baseRemote = record?.access.remoteRoot ?? remoteRoot
            return GitHandoffAIPrompt.Entry(
                path: repoPath,
                localPath: GitHandoffAIPrompt.joinPath(baseLocal, repoPath),
                remotePath: baseRemote.map { GitHandoffAIPrompt.joinPath($0, repoPath) },
                status: status,
                record: record,
                skippedReason: automation.skipped[repoPath],
                isUnindexed: automation.unindexed.contains(repoPath)
            )
        }

        let entries: [GitHandoffAIPrompt.Entry]
        if let path {
            entries = [makeEntry(for: path)]
        } else {
            var collected: [GitHandoffAIPrompt.Entry] = []
            var seen = Set<String>()
            for status in statuses where status.phase != .ready {
                if seen.insert(status.handoff.path).inserted {
                    collected.append(makeEntry(for: status.handoff.path))
                }
            }
            for repoPath in automation.skipped.keys where !automation.unindexed.contains(repoPath) {
                if seen.insert(repoPath).inserted {
                    collected.append(makeEntry(for: repoPath))
                }
            }
            entries = collected.sorted {
                if $0.attentionRank != $1.attentionRank { return $0.attentionRank < $1.attentionRank }
                return $0.path.localizedStandardCompare($1.path) == .orderedAscending
            }
        }

        let folderStateText: String = switch folder?.state {
        case .upToDate: "upToDate"
        case .scanning: "scanning"
        case .waiting: "waiting"
        case .preparing: "preparing"
        case .syncing: "syncing"
        case .cleaning: "cleaning"
        case .outOfDate: "outOfDate"
        case .paused: "paused"
        case .failed(let message): "failed (\(message))"
        case .unknown, nil: "unknown"
        }

        let context = GitHandoffAIPrompt.Context(
            folderName: folderName,
            folderID: folderID,
            folderState: folderStateText,
            failedItems: folder?.failedItems ?? 0,
            neededBytes: folder?.neededBytes ?? 0,
            localRoot: localRoot,
            serverName: serverName,
            sshTarget: sshTarget,
            remoteRoot: remoteRoot,
            ignorePatterns: ignorePatterns,
            includeFiles: includeFiles,
            automationMessage: automation.message,
            entries: entries
        )
        return GitHandoffAIPrompt.build(context, singleRepository: path != nil)
    }
}
