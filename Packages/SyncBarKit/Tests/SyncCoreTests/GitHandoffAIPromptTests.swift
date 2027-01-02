import Foundation
import ServerSetup
import Testing
@testable import SyncCore

struct GitHandoffAIPromptTests {
    @Test func singleRepositoryPromptIncludesFullCheckoutDeliveryAndWorktreeContext() {
        let access = GitHandoffAccess(target: SSHTarget(destination: "me@box", port: 2222),
                                      localRoot: "/Users/me/Projects", remoteRoot: "/home/me/Projects")
        let handoff = GitHandoff(folderID: "projects", serverID: DemoScenario.serverID, path: "shop/backend")
        let baseRev = GitHandoffStatus.Revision(branch: "main", commit: "12499ae2e5c23695cd2a382aa95bd265264bb592")
        let macRev = GitHandoffStatus.Revision(branch: "main", commit: "12499ae2e5c23695cd2a382aa95bd265264bb592")
        let srvRev = GitHandoffStatus.Revision(branch: "main", commit: "e963252f00000000000000000000000000000000")
        let baseline = GitCheckpoint(revision: baseRev, index: "fb2423583c833578")
        let staged = GitCheckpoint(revision: baseRev, index: "02c0d13f085ee45e")
        let delivery = GitStageDelivery(fromMac: false, before: baseline, staged: staged)
        var record = GitHandoffRecord(
            handoff: handoff, access: access, localIdentity: "loc", remoteIdentity: "rem",
            baseline: baseline,
            agreedBranches: ["main": baseRev.commit, "feature/picker": "c8c4f74c9b3f379f61b6e985a5dab105a1b8e478"],
            delivery: delivery
        )
        record.autoMergeDisabled = true

        let review = GitBranchReview(
            name: "feature/picker",
            kind: .deleted,
            localTip: nil,
            remoteTip: "c8c4f74c9b3f379f61b6e985a5dab105a1b8e478",
            destination: .server,
            remoteOccupiedWorktree: "/home/me/Projects/shop/worktrees/backend-picker",
            remoteWorktree: GitOccupiedWorktree(path: "/home/me/Projects/shop/worktrees/backend-picker", state: .dirty),
            mergeStatus: .patchMerged,
            canUpdateMac: true,
            canUpdateServer: false,
            localIdentity: "loc",
            remoteIdentity: "rem",
            checkpoint: baseline,
            files: "same"
        )
        let status = GitHandoffStatus(
            handoff: handoff, phase: .review,
            message: "The active branch, staging and saved files matched. “feature/picker” needs review.",
            local: macRev, remote: srvRev, checkedAt: .now, reviews: [review], autoMerge: false
        )

        let context = GitHandoffAIPrompt.Context(
            folderName: "Projects", folderID: "projects", folderState: "upToDate",
            failedItems: 0, neededBytes: 0,
            localRoot: access.localRoot, serverName: "homeserver", sshTarget: access.target,
            remoteRoot: access.remoteRoot, ignorePatterns: [".git", "#include sync-ignore.txt"],
            includeFiles: ["sync-ignore.txt"], automationMessage: nil,
            entries: [
                .init(path: handoff.path, localPath: "/Users/me/Projects/shop/backend",
                      remotePath: "/home/me/Projects/shop/backend",
                      status: status, record: record, skippedReason: nil, isUnindexed: false),
            ]
        )

        let prompt = GitHandoffAIPrompt.build(context, singleRepository: true)
        #expect(prompt.contains("Help me resolve this SyncBar Git Handoff issue for `shop/backend`"))
        #expect(prompt.contains("ask me to confirm before making any destructive or history-changing changes"))
        #expect(prompt.contains("ssh -p 2222 me@box"))
        #expect(prompt.contains("`/Users/me/Projects/shop/backend`"))
        #expect(prompt.contains("`/home/me/Projects/shop/backend`"))
        #expect(prompt.contains("SyncBar saved baseline: `main` @ `12499ae2e5c2` (index `fb2423583c83`)"))
        #expect(prompt.contains("Auto-merge independent commits: off"))
        #expect(prompt.contains("Pending staging delivery receipt:"))
        #expect(prompt.contains("`feature/picker` (deleted on one device)"))
        #expect(prompt.contains("already integrated into an agreed branch (squash- or rebase-merged)"))
        #expect(prompt.contains("Occupied linked worktree on homeserver: `/home/me/Projects/shop/worktrees/backend-picker` (dirty — uncommitted changes)"))
        #expect(prompt.contains("Direct ref update blocked on: homeserver"))
        #expect(prompt.contains("last agreed `c8c4f74c9b3f`"))
    }

    @Test func folderPromptIncludesIgnoreContextForWaitingFileMismatchAndFormatsMultipleIssues() {
        let access = GitHandoffAccess(target: SSHTarget(destination: "homeserver"),
                                      localRoot: "/Users/me/Projects", remoteRoot: "/home/me/Projects")
        let galleryHandoff = GitHandoff(folderID: "projects", serverID: DemoScenario.serverID, path: "apps/gallery")
        let galleryStatus = GitHandoffStatus(
            handoff: galleryHandoff, phase: .waiting,
            message: "Saved files differ: runtime/dist/mock.js (contents differ), runtime/dist/gallery.css (contents differ). Wait for sync, or check exclusions and permissions.",
            local: .init(branch: "main", commit: "3cc79ad00000"),
            remote: .init(branch: "main", commit: "1073f8aa0000")
        )
        let context = GitHandoffAIPrompt.Context(
            folderName: "Projects", folderID: "projects", folderState: "upToDate",
            failedItems: 0, neededBytes: 0,
            localRoot: access.localRoot, serverName: "homeserver", sshTarget: access.target,
            remoteRoot: access.remoteRoot,
            ignorePatterns: ["// comment", ".git", "#include sync-ignore.txt"],
            includeFiles: ["sync-ignore.txt"],
            automationMessage: nil,
            entries: [
                .init(path: "apps/gallery", localPath: "/Users/me/Projects/apps/gallery",
                      remotePath: "/home/me/Projects/apps/gallery",
                      status: galleryStatus, record: nil, skippedReason: nil, isUnindexed: false),
                .init(path: "broken/repo", localPath: "/Users/me/Projects/broken/repo",
                      remotePath: "/home/me/Projects/broken/repo",
                      status: nil, record: nil, skippedReason: "A checkout exists on only one device.", isUnindexed: false),
            ]
        )

        let prompt = GitHandoffAIPrompt.build(context, singleRepository: false)
        #expect(prompt.contains("Help me resolve 2 outstanding SyncBar Git Handoff issues in folder `Projects`"))
        #expect(prompt.contains("`ssh homeserver`"))
        #expect(prompt.contains("Syncthing ignore file: `/Users/me/Projects/.stignore`"))
        #expect(prompt.contains("Included ignore files: `/Users/me/Projects/sync-ignore.txt`"))
        #expect(prompt.contains("Active `.stignore` lines: `.git`, `#include sync-ignore.txt`"))
        #expect(!prompt.contains("// comment"))
        #expect(prompt.contains("### `apps/gallery` — Waiting"))
        #expect(prompt.contains("runtime/dist/mock.js (contents differ)"))
        #expect(prompt.contains("### `broken/repo` — Skipped"))
    }
}
