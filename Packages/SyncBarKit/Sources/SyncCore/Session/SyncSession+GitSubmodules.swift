import Foundation

extension GitHandoff {
    func child(_ relative: String) -> GitHandoff {
        GitHandoff(folderID: folderID, serverID: serverID, path: path.isEmpty ? relative : path + "/" + relative)
    }
}

extension GitHandoffPair.State {
    var readyMessage: String {
        let base = "All local branches, staging and saved files matched."
        let names = submodulePaths
        guard !names.isEmpty else { return base + " Stashes stay local." }
        let subject = names.count == 1 ? "“\(names[0])” has its own Git Handoff." : "\(names.count) submodules have their own Git Handoffs."
        return "\(base) \(subject) The parent syncs the recorded commits without switching those checkouts."
    }
}

extension SyncSession {
    /// Bind each child to its enrollment on the same share, server and roots.
    /// The peer further restricts this list to descendants of each batch item.
    func handoffPair(_ handoff: GitHandoff, access: GitHandoffAccess, exclusions: [String], batch: Bool = false) -> GitHandoffPair {
        let records = memory.gitHandoffs.filter {
            $0.handoff.folderID == handoff.folderID && $0.handoff.serverID == handoff.serverID
        }
        return GitHandoffPair(access, path: batch ? "" : handoff.path, run: runGitHandoff, runFramed: runGitFramed,
                              runStream: runGitStream, exclusions: exclusions, enrollments: records)
    }

    /// A parent cannot vouch for the contents of a child. Require the child
    /// to have passed its own recent check, including staging and saved files.
    func validateSubmodules(_ paths: [String], of parent: GitHandoff, access: GitHandoffAccess, now: Date = .now) throws {
        for path in paths {
            let child = parent.child(path)
            guard let record = memory.gitHandoffs.first(where: { $0.handoff == child && $0.access == access }) else {
                throw ActionError("Enable Git Handoff for “\(child.path)” on both devices before syncing its parent.")
            }
            guard let status = gitChecks[child.id], status.phase == .ready, let checked = status.checkedAt,
                  now.timeIntervalSince(checked) < Self.gitReadyFreshness, record.delivery == nil,
                  status.local == record.baseline.revision, status.remote == record.baseline.revision, !hasConflict(in: child) else {
                throw ActionError("Waiting for “\(child.path)” to be Ready. Check that repository first. Its parent will retry automatically.",
                                  retryable: true)
            }
        }
    }

    /// Cancel an in-flight parent check and clear any earlier unsupported-
    /// submodule backoff when the set of trusted checkouts changes.
    func invalidateParents(of child: GitHandoff) {
        for record in memory.gitHandoffs {
            let parent = record.handoff
            guard parent.folderID == child.folderID, parent.serverID == child.serverID, parent != child,
                  parent.path.isEmpty || child.path.hasPrefix(parent.path + "/") else { continue }
            gitEpochs[parent.id, default: 0] += 1
            gitChecks[parent.id] = nil
            gitRetryAfter[parent.id] = nil
            gitFailures[parent.id] = nil
        }
    }
}
