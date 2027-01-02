import Foundation
import SyncthingKit

extension SyncSession {
    public func setAutomaticGitHandoff(folderID: String, enabled: Bool) async throws {
        try await waitForBackgroundGitFolder(folderID)
        guard !gitBatchFolders.contains(folderID) else { throw ActionError("A folder check is already running.") }
        var settings = memory.gitDiscovery[folderID]
        if enabled {
            guard let peers = makeSnapshot().folder(folderID)?.sharedWith, peers.count == 1, let id = peers.first else {
                throw ActionError("Choose a folder shared with one trusted SSH server.")
            }
            let root = GitHandoff(folderID: folderID, serverID: id, path: "")
            gitBatchFolders.insert(folderID)
            defer { gitBatchFolders.remove(folderID) }
            let scope = try await automaticAccess(root, installing: true, expected: settings?.enabled == true ? settings?.access : nil)
            settings = GitDiscoverySettings(serverID: id, access: scope.access, enabled: true,
                                            excluded: settings?.excluded ?? [], createsCheckouts: true)
        } else {
            settings?.enabled = false
        }
        var discovery = memory.gitDiscovery
        discovery[folderID] = settings
        try saveHandoffs(memory.gitHandoffs, discovery: discovery)
        gitScans[folderID] = nil
        gitAutomation[folderID] = nil
        publish()
        if enabled {
            // Excluding Git triggers rescans. Existing checkouts are only inspected during setup.
            do { try await scanGitFolder(folderID, manual: true, allowTransfer: false, createMissing: true) }
            catch is GitHandoffWait { /* The next automatic pass retries after the rescan. */ }
        }
    }

    public func checkAllGitHandoffs(folderID: String) async throws {
        if memory.gitDiscovery[folderID]?.enabled == true {
            try await scanGitFolder(folderID, manual: true, allowTransfer: true)
        } else {
            let records = memory.gitHandoffs.filter { $0.handoff.folderID == folderID }
            for record in records.sorted(by: { $0.handoff.path.count > $1.handoff.path.count }) {
                try await checkGitHandoff(record.handoff)
            }
        }
    }

    func deferGitRetry(_ handoff: GitHandoff) {
        let count = min((gitFailures[handoff.id]?.count ?? 0) + 1, 6)
        gitFailures[handoff.id] = (count, .now + min(300, 30 * pow(2, Double(count))))
    }

    private static let gitCheckableStates: Set<String> = ["idle", "syncing", "sync-preparing", "sync-waiting"]

    private func due(_ record: GitHandoffRecord, now: Date = .now) -> Bool {
        let id = record.handoff.id
        guard !gitBusy.contains(id), (gitFailures[id]?.retry ?? .distantPast) <= now else { return false }
        guard let status = gitChecks[id] else { return true }
        if status.checkedAt == .distantPast { return true }
        switch status.phase {
        case .ready, .review:
            return now.timeIntervalSince(status.checkedAt ?? .distantPast) >= 20
        case .waiting:
            return (gitRetryAfter[id] ?? .distantPast) <= now
        case .checking:
            return false
        case .blocked:
            return true
        }
    }

    func waitForNextGitCheck() async {
        if !gitWakeRequested {
            let now = Date.now
            let hasWaiting = memory.gitHandoffs.contains { record in
                let id = record.handoff.id
                guard !gitBusy.contains(id), (gitFailures[id]?.retry ?? .distantPast) <= now else { return false }
                let phase = gitChecks[id]?.phase
                return phase == nil || phase == .waiting
            }
            let delay: TimeInterval = hasWaiting ? 4 : 10
            let wait = Task<Void, Never> { try? await Task.sleep(for: .seconds(delay)) }
            gitWait = wait
            await wait.value
        }
        gitWakeRequested = false
        let sinceLast = Date.now.timeIntervalSince(lastGitLoopAt)
        if sinceLast < 0.75 && !Task.isCancelled {
            try? await Task.sleep(for: .seconds(0.75 - sinceLast))
        }
    }

    func wakeGitHandoffs() {
        gitWakeRequested = true
        gitWait?.cancel()
    }

    func noteGitFoldersSettled(_ folders: Set<String>) {
        let now = Date.now
        var shouldWake = false
        for folder in folders {
            let hasAutomatic = memory.gitDiscovery[folder]?.enabled == true
            let records = memory.gitHandoffs.filter { $0.handoff.folderID == folder }
            guard hasAutomatic || !records.isEmpty else { continue }
            for record in records {
                let id = record.handoff.id
                guard !gitBusy.contains(id), (gitFailures[id]?.retry ?? .distantPast) <= now else { continue }
                let phase = gitChecks[id]?.phase
                if phase == nil || phase == .waiting {
                    gitRetryAfter[id] = nil
                    shouldWake = true
                }
            }
            if hasAutomatic, let nextScan = gitScans[folder], nextScan <= now {
                shouldWake = true
            }
        }
        if shouldWake { wakeGitHandoffs() }
    }

    /// Paused here, by hand or by a rule. Syncthing can take a moment longer to report the connection as closed.
    private func isGitPaused(folder: String, server: DeviceID) -> Bool {
        pauseChanges != 0 || memory.pause?.devices.contains(server) == true
            || state.configuration?.folders.first { $0.id == folder }?.paused == true
            || state.configuration?.devices.first { $0.deviceID == server }?.paused == true
    }

    func checkGitHandoffs() async {
        lastGitLoopAt = .now
        guard !isQuitting, !Task.isCancelled, phase == .running, pauseChanges == 0 else { return }
        let automatic = memory.gitDiscovery.filter(\.value.enabled)
        for (folder, settings) in automatic {
            guard state.connections[settings.serverID.rawValue]?.connected == true, !isGitPaused(folder: folder, server: settings.serverID),
                  let folderState = state.folders[folder]?.state, Self.gitCheckableStates.contains(folderState),
                  !gitBatchFolders.contains(folder),
                  gitScans[folder] == nil || .now >= gitScans[folder]! ||
                    memory.gitHandoffs.contains(where: { $0.handoff.folderID == folder && due($0) }) else { continue }
            try? await scanGitFolder(folder, manual: false, allowTransfer: true)
        }
        for record in memory.gitHandoffs.sorted(by: { $0.handoff.path.count > $1.handoff.path.count })
            where automatic[record.handoff.folderID] == nil && due(record) {
            guard !isQuitting, !Task.isCancelled, phase == .running else { return }
            let handoff = record.handoff
            guard state.connections[handoff.serverID.rawValue]?.connected == true, !isGitPaused(folder: handoff.folderID, server: handoff.serverID),
                  let folderState = state.folders[handoff.folderID]?.state, Self.gitCheckableStates.contains(folderState) else { continue }
            let silent = gitChecks[handoff.id]?.phase == .ready
                || gitChecks[handoff.id]?.phase == .review
                || gitChecks[handoff.id]?.phase == .blocked
            try? await checkGitHandoff(handoff, silent: silent, background: true)
        }
    }

    /// Validate both daemons once per folder. Only the read-only inspection is
    /// shared. An actual metadata update always gets its own fresh safety gate.
    func scanGitFolder(_ folder: String, manual: Bool, allowTransfer: Bool, createMissing: Bool = false) async throws {
        guard let settings = memory.gitDiscovery[folder], settings.enabled else { return }
        if manual { try await waitForBackgroundGitFolder(folder) }
        guard gitBatchFolders.insert(folder).inserted else { throw ActionError("This folder is already being checked.") }
        if !manual { gitBackgroundFolders.insert(folder) }
        let discover = manual || (gitScans[folder] ?? .distantPast) <= .now
        let showScanning = discover && (manual || gitScans[folder] == nil)
        if showScanning { gitAutomation[folder, default: .init()].isScanning = true }
        if manual { gitAutomation[folder]?.message = nil }
        if showScanning || manual { publish() }
        let setupEpoch = gitSetupEpoch
        defer {
            gitBatchFolders.remove(folder)
            if !manual { finishBackgroundGitFolder(folder) }
            gitAutomation[folder]?.isScanning = false
            publish()
        }
        let root = GitHandoff(folderID: folder, serverID: settings.serverID, path: "")
        do {
            let records = memory.gitHandoffs.filter { $0.handoff.folderID == folder }
            let scheduled = records.filter { record in
                let h = record.handoff
                guard !gitBusy.contains(h.id), manual || due(record) else { return false }
                guard record.access == settings.access, h.serverID == settings.serverID else {
                    deferGitRetry(h)
                    gitChecks[h.id] = GitHandoffStatus(handoff: h, phase: .blocked,
                        message: "The enrolled folder or SSH server changed. Review setup.", checkedAt: .now)
                    return false
                }
                return true
            }
            let scope = try await automaticAccess(root, expected: settings.access,
                                                  candidates: scheduled.map(\.handoff.path),
                                                  allowPartialBusy: true)
            gitAutomation[folder]?.message = nil

            // Mark only repositories whose own files are currently syncing; leave untouched repositories alone.
            let busyMessage = "Waiting for files in this repository to finish syncing on both devices."
            var markedBusy = false
            for record in records where !gitBusy.contains(record.handoff.id) && scope.isBusy(path: record.handoff.path) {
                let h = record.handoff
                let last = gitChecks[h.id]
                gitEpochs[h.id, default: 0] += 1
                gitRetryAfter[h.id] = .now + 4
                gitChecks[h.id] = GitHandoffStatus(handoff: h, phase: .waiting, message: busyMessage,
                                                   local: last?.local, remote: last?.remote, checkedAt: .now)
                markedBusy = true
            }
            if markedBusy { publish() }

            var new: [String] = []
            var missing: [String: Bool] = [:]
            if discover {
                let access = scope.access
                async let here = GitDiscovery.paths(root: access.localRoot, target: nil, run: runGitHandoff)
                async let there = GitDiscovery.paths(root: access.remoteRoot, target: access.target, run: runGitHandoff)
                let (first, second) = try await (here, there)
                let mac = Set(first), server = Set(second)
                let known = Set(records.map(\.handoff.path)).union(settings.excluded)
                var skipped = [String: String]()
                var unindexed = Set<String>()
                let candidates = server.union(mac).subtracting(known).sorted()
                let quietCandidates = candidates.filter { !scope.isBusy(path: $0) }
                var deferredBusyCandidate = quietCandidates.count < candidates.count
                let candidateScope = quietCandidates.isEmpty ? nil :
                    try await automaticAccess(root, expected: settings.access, candidates: quietCandidates,
                                              allowPartialBusy: true)
                let indexed = candidateScope?.indexed ?? []
                for path in quietCandidates {
                    if candidateScope?.isBusy(path: path) == true {
                        deferredBusyCandidate = true
                        if let reason = gitAutomation[folder]?.skipped[path] {
                            skipped[path] = reason
                            if gitAutomation[folder]?.unindexed.contains(path) == true { unindexed.insert(path) }
                        }
                        continue
                    }
                    let h = GitHandoff(folderID: folder, serverID: settings.serverID, path: path)
                    if !manual, let retry = gitFailures[h.id]?.retry, retry > .now,
                       let reason = gitAutomation[folder]?.skipped[path] {
                        skipped[path] = reason
                        if gitAutomation[folder]?.unindexed.contains(path) == true { unindexed.insert(path) }
                        continue
                    }
                    do {
                        _ = try GitHandoffRule(path: path)
                        guard indexed.contains(path) else {
                            unindexed.insert(path)
                            throw ActionError("This directory isn’t indexed on both devices. Check the folder’s ignore rules.")
                        }
                        guard !hasConflict(in: h) else {
                            throw ActionError("Review file conflicts in Activity before enabling handoff.")
                        }
                        if mac.contains(path) && server.contains(path) {
                            new.append(path)
                        } else if settings.createsCheckouts == true && (allowTransfer || createMissing) {
                            missing[path] = mac.contains(path)
                        } else {
                            skipped[path] = "A checkout exists on only one device. Turn on Create missing checkouts or set up the other checkout manually."
                        }
                    } catch { skipped[path] = error.localizedDescription }
                }
                for path in candidates where scope.isBusy(path: path) {
                    if let reason = gitAutomation[folder]?.skipped[path] {
                        skipped[path] = reason
                        if gitAutomation[folder]?.unindexed.contains(path) == true { unindexed.insert(path) }
                    }
                }
                gitAutomation[folder]?.skipped = skipped
                gitAutomation[folder]?.unindexed = unindexed
                gitScans[folder] = .now + (deferredBusyCandidate ? 15 : 300)
            }
            let active = scheduled.filter { record in
                let h = record.handoff
                guard !gitBusy.contains(h.id), memory.gitHandoffs.contains(record), !scope.isBusy(path: h.path) else { return false }
                if !scope.indexed.contains(h.path) {
                    deferGitRetry(h)
                    gitChecks[h.id] = GitHandoffStatus(handoff: h, phase: .blocked,
                        message: "This repository is no longer indexed on both devices. Check the folder’s ignore rules.", checkedAt: .now)
                    return false
                }
                return true
            }
            let childrenFirst = active.map(\.handoff).sorted { $0.path.count > $1.path.count }
            try await inspectGroup(childrenFirst, records: records, settings: settings, scope: scope,
                                   manual: manual, allowTransfer: allowTransfer)
            // Persist child enrollments before inspecting or creating parents.
            // A nested checkout changes how its parent lists untracked files.
            let levels = Dictionary(grouping: new + missing.keys.sorted()) { $0.split(separator: "/").count }
            for depth in levels.keys.sorted(by: >) {
                var paths = [String]()
                for path in levels[depth, default: []] {
                    guard let fromMac = missing[path] else { paths.append(path); continue }
                    try Task.checkCancellation()
                    let h = GitHandoff(folderID: folder, serverID: settings.serverID, path: path)
                    guard !gitBusy.contains(h.id), memory.gitDiscovery[folder] == settings else { continue }
                    gitBusy.insert(h.id)
                    if !manual { gitBackgroundBusy.insert(h.id) }
                    defer {
                        gitBusy.remove(h.id)
                        if !manual { finishBackgroundGitCheck(id: h.id) }
                    }
                    do {
                        try await createGitCheckout(h, fromMac: fromMac, settings: settings)
                    } catch {
                        if error.isServerUnreachable || setupEpoch != gitSetupEpoch { throw error }
                        if !(error is GitHandoffWait) && (error as? ActionError)?.retryable != true { deferGitRetry(h) }
                        gitAutomation[folder]?.skipped[path] = error.localizedDescription
                    }
                }
                for offset in stride(from: 0, to: paths.count, by: 4) {
                    let entries = paths.dropFirst(offset).prefix(4).map { GitHandoff(folderID: folder, serverID: settings.serverID, path: $0) }
                    try await inspectGroup(entries, records: [], settings: settings, scope: scope, manual: true, allowTransfer: false)
                }
            }
        } catch {
            // Whatever a pause has cut short says nothing about the repositories. They are checked again afterwards.
            if setupEpoch != gitSetupEpoch || isGitPaused(folder: folder, server: settings.serverID) {
                if discover { gitScans[folder] = .now + 10 }
            } else if error is GitHandoffWait {
                if discover { gitScans[folder] = .now + 10 }
                for record in memory.gitHandoffs where record.handoff.folderID == folder && !gitBusy.contains(record.handoff.id) {
                    let h = record.handoff
                    let existing = gitChecks[h.id]
                    if existing?.phase == .ready || existing?.phase == .review || existing?.phase == .blocked { continue }
                    gitRetryAfter[h.id] = .now + 4
                    gitChecks[h.id] = GitHandoffStatus(handoff: h, phase: .waiting,
                                                       message: error.localizedDescription,
                                                       local: existing?.local, remote: existing?.remote, checkedAt: existing?.checkedAt)
                }
            } else {
                gitAutomation[folder]?.message = error.localizedDescription
                if discover { gitScans[folder] = .now + 30 }
                for record in memory.gitHandoffs where record.handoff.folderID == folder && !gitBusy.contains(record.handoff.id) {
                    let h = record.handoff
                    if error.isServerUnreachable {
                        noteUnreachable(h, because: error)
                        continue
                    }
                    let existing = gitChecks[h.id]
                    gitChecks[h.id] = GitHandoffStatus(handoff: h, phase: .blocked,
                                                       message: error.localizedDescription,
                                                       local: existing?.local, remote: existing?.remote, checkedAt: .now)
                }
            }
            throw error
        }
    }

    private func inspectGroup(_ handoffs: [GitHandoff], records: [GitHandoffRecord], settings: GitDiscoverySettings,
                              scope: GitFolderAccess, manual: Bool, allowTransfer: Bool) async throws {
        let enrolling = records.isEmpty
        let group = handoffs.filter { h in
            !gitBusy.contains(h.id) && (!enrolling || !memory.gitHandoffs.contains {
                $0.handoff.folderID == h.folderID && $0.handoff.path == h.path
            })
        }
        guard let first = group.first else { return }
        let folder = first.folderID
        let setupEpoch = gitSetupEpoch
        var tokens = [GitHandoff.ID: Int]()
        var silentChecks = Set<GitHandoff.ID>()
        var changedUI = false
        for h in group {
            gitBusy.insert(h.id)
            if !manual { gitBackgroundBusy.insert(h.id) }
            tokens[h.id] = gitEpochs[h.id] ?? 0
            let last = gitChecks[h.id]
            // Preserve the quiet period across background polls and Check All.
            let isSilent = last?.mergeWait != nil ||
                (!manual && !enrolling && (last?.phase == .ready || last?.phase == .review || last?.phase == .blocked))
            if isSilent {
                silentChecks.insert(h.id)
            } else {
                gitChecks[h.id] = GitHandoffStatus(handoff: h, phase: .checking, message: "Checking both devices…",
                                                   local: last?.local, remote: last?.remote)
                changedUI = true
            }
        }
        var released = Set<GitHandoff.ID>()
        defer {
            for h in group where !released.contains(h.id) {
                gitBusy.remove(h.id)
                if !manual { finishBackgroundGitCheck(id: h.id) }
                if gitChecks[h.id]?.phase == .checking { gitChecks[h.id] = nil }
            }
            publish()
        }
        if changedUI { publish() }
        let pair = handoffPair(first, access: scope.access, exclusions: scope.exclusions, batch: true)
        let paths = group.map(\.path)
        let cache = manual ? [:] : Dictionary(group.compactMap { h in gitDigests[h.id].map { (h.path, $0) } },
                                               uniquingKeysWith: { first, _ in first })
        var observedAt = Date.now
        async let here = pair.local.batch(paths, preflight: enrolling, cache: cache.mapValues(\.local))
        async let there = pair.remote.batch(paths, preflight: enrolling, cache: cache.mapValues(\.remote))
        let (initialLocal, initialRemote) = try await (here, there)
        let local: [GitHandoffPeer.Response], remote: [GitHandoffPeer.Response]
        if enrolling {
            // A history check may take minutes. Revalidate both working copies and
            // the share before recording a baseline, even for the first item.
            func caches(_ responses: [GitHandoffPeer.Response]) -> [String: GitDigestCache] {
                Dictionary(uniqueKeysWithValues: zip(paths, responses).compactMap { path, response in
                    response.cache.map { (path, $0) }
                })
            }
            let left = caches(initialLocal), right = caches(initialRemote)
            observedAt = .now
            async let checkedLocal = pair.local.batch(paths, preflight: false, cache: left)
            async let checkedRemote = pair.remote.batch(paths, preflight: false, cache: right)
            (local, remote) = try await (checkedLocal, checkedRemote)
            for attempt in 0...3 {
                do {
                    let verified = try await automaticAccess(first, expected: settings.access, candidates: paths)
                    guard verified.indexed == Set(paths), verified.exclusions == scope.exclusions else { throw GitHandoffWait() }
                    break
                } catch is GitHandoffWait where attempt < 3 {
                    try await Task.sleep(for: .seconds(3))
                }
            }
        } else {
            (local, remote) = (initialLocal, initialRemote)
        }
        // When refreshing enrolled checkouts, confirm clean no-op Ready repositories
        // first so slow pack transfers on one repo don't delay Ready status on the rest.
        let order: [Int]
        if enrolling {
            order = Array(group.indices)
        } else {
            var fast = [Int](), slow = [Int]()
            for index in group.indices {
                let h = group[index]
                if initialLocal[index].error == nil, initialRemote[index].error == nil,
                   let a = initialLocal[index].state, let b = initialRemote[index].state,
                   let record = records.first(where: { $0.handoff == h }),
                   record.access == scope.access, record.handoff.serverID == settings.serverID,
                   a.git == b.git, a.branches == b.branches, a.files == b.files,
                   (a.submodules ?? [:]).isEmpty, (b.submodules ?? [:]).isEmpty,
                   a.identity == record.localIdentity || a.legacyIdentity == record.localIdentity,
                   b.identity == record.remoteIdentity || b.legacyIdentity == record.remoteIdentity,
                   !hasConflict(in: h) {
                    fast.append(index)
                } else {
                    slow.append(index)
                }
            }
            order = fast + slow
        }
        var added = [GitHandoffRecord]()
        for index in order {
            let h = group[index]
            try Task.checkCancellation()
            guard !isQuitting, memory.gitDiscovery[folder] == settings, phase == .running,
                  memory.sshTargets[h.serverID] == settings.access.target else { throw GitHandoffWait() }
            let token = tokens[h.id] ?? 0
            guard setupEpoch == gitSetupEpoch, (gitEpochs[h.id] ?? 0) == token else {
                if enrolling { gitAutomation[folder]?.skipped[h.path] = "Files changed during setup. Check again after sync finishes." }
                continue
            }
            do {
                guard !hasConflict(in: h) else {
                    throw ActionError("Review this repository’s file conflicts in Activity before switching devices.")
                }
                let a = try initialLocal[index].checked(server: false), b = try initialRemote[index].checked(server: true)
                guard try local[index].checked(server: false) == a, try remote[index].checked(server: true) == b else {
                    throw ActionError("The checkout changed during setup. Check again after sync finishes.")
                }
                let state = GitHandoffPair.State(local: a, remote: b)
                if let l = local[index].cache, let r = remote[index].cache { gitDigests[h.id] = (l, r) }
                if enrolling {
                    let baseline = try state.common(allowPendingBranches: true)
                    try validateSubmodules(state.submodulePaths, of: h, access: scope.access)
                    gitFailures[h.id] = nil
                    gitRetryAfter[h.id] = nil
                    added.append(.init(handoff: h, access: scope.access, localIdentity: a.identity, remoteIdentity: b.identity, baseline: baseline, agreedBranches: state.agreements()))
                    let ready = a.branches == b.branches
                    gitChecks[h.id] = GitHandoffStatus(handoff: h, phase: ready ? .ready : .waiting,
                        message: ready ? state.readyMessage
                                       : "Waiting for the next check to sync all local branches.",
                        local: a.git.revision, remote: b.git.revision, checkedAt: observedAt, submodules: state.submodulePaths)
                } else if let record = records.first(where: { $0.handoff == h }) {
                    guard record.access == scope.access, record.handoff.serverID == settings.serverID else {
                        throw ActionError("The enrolled folder or SSH server changed. Review setup.")
                    }
                    await reconcile(record, allowTransfer: allowTransfer, checked: state, observedAt: observedAt,
                                    exclusions: scope.exclusions, token: token, silent: silentChecks.contains(h.id))
                }
            } catch {
                let waiting = (error as? ActionError)?.retryable == true
                if waiting {
                    gitFailures[h.id] = nil
                    gitRetryAfter[h.id] = .now + 4
                } else {
                    gitRetryAfter[h.id] = nil
                    deferGitRetry(h)
                }
                if enrolling { gitAutomation[folder]?.skipped[h.path] = error.localizedDescription }
                else {
                    let last = gitChecks[h.id]
                    gitChecks[h.id] = GitHandoffStatus(handoff: h, phase: waiting ? .waiting : .blocked,
                                                       message: error.localizedDescription,
                                                       local: last?.local, remote: last?.remote, checkedAt: .now)
                }
            }
            // Release each completed repository immediately so already-Ready repos
            // aren't held busy while slower sibling transfers finish.
            if !enrolling {
                released.insert(h.id)
                gitBusy.remove(h.id)
                if !manual { finishBackgroundGitCheck(id: h.id) }
                if gitChecks[h.id]?.phase == .checking { gitChecks[h.id] = nil }
            }
        }
        if !added.isEmpty { try saveHandoffs(memory.gitHandoffs + added) }
    }
}
