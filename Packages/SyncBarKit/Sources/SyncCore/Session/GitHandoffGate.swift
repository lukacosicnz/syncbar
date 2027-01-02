import Foundation
import ServerSetup
import SyncthingKit

struct GitHandoffAccess: Equatable, Codable, Sendable {
    let target: SSHTarget
    let localRoot: String
    let remoteRoot: String
}

enum GitPathScope {
    /// True if a file or directory at `change` can affect a target path in the same share.
    /// Empty `target` represents the share root, which overlaps every path.
    /// Uses case-insensitive matching so macOS APFS case collisions are never missed.
    static func overlaps(_ target: String, with change: String) -> Bool {
        let a = normalize(target), b = normalize(change)
        if a.isEmpty || b.isEmpty { return true }
        return a == b || b.hasPrefix(a + "/") || a.hasPrefix(b + "/")
    }

    static func normalize(_ path: String) -> String {
        var result = path.replacingOccurrences(of: "\\", with: "/")
        while result.hasPrefix("/") { result.removeFirst() }
        while result.hasSuffix("/") { result.removeLast() }
        return result.lowercased()
    }

    /// Extract `#include` ignore files referenced by `.stignore` (and nested local includes) so a pending
    /// ignore-rule update conservatively pauses the whole share until both devices agree on exclusions.
    static func includeTargets(in rules: IgnoreList, localRoot: String?) -> Set<String> {
        var targets = Set<String>()
        var queue = [String]()
        func parse(_ lines: [String]) {
            for raw in lines {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.lowercased().hasPrefix("#include ") else { continue }
                var target = String(line.dropFirst("#include ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                while target.hasPrefix("/") { target.removeFirst() }
                if !target.isEmpty, targets.insert(target).inserted {
                    queue.append(target)
                }
            }
        }
        parse(rules.ignore)
        if let localRoot {
            let rootURL = URL(filePath: localRoot, directoryHint: .isDirectory).resolvingSymlinksInPath().standardizedFileURL
            let rawRoot = rootURL.path(percentEncoded: false)
            let rootPrefix = rawRoot.hasSuffix("/") ? rawRoot : rawRoot + "/"
            var visited = 0
            while !queue.isEmpty && visited < 16 {
                let next = queue.removeFirst()
                visited += 1
                let candidate = rootURL.appending(path: next).resolvingSymlinksInPath().standardizedFileURL
                let path = candidate.path(percentEncoded: false)
                guard path.hasPrefix(rootPrefix),
                      let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                      (attrs[.type] as? FileAttributeType) == .typeRegular,
                      let size = attrs[.size] as? Int64, size <= 1024 * 1024,
                      let text = try? String(contentsOf: candidate, encoding: .utf8) else { continue }
                parse(text.components(separatedBy: .newlines))
            }
        }
        return targets
    }
}

struct GitFolderAccess: Sendable {
    let access: GitHandoffAccess
    let exclusions: [String]
    let indexed: Set<String>
    let localShares: [String]
    let remoteShares: [String]
    let folderBusy: Bool
    let pendingPaths: Set<String>
    let includeFiles: Set<String>

    func isBusy(path: String) -> Bool {
        folderBusy || pendingPaths.contains { GitPathScope.overlaps(path, with: $0) }
    }

    func isBusy(paths: [String]) -> Bool {
        folderBusy || paths.contains { isBusy(path: $0) }
    }
}

extension SyncSession {
    /// Find both checkouts for a read-only Git preflight, before changing either ignore file.
    func handoffLocations(_ handoff: GitHandoff) async throws -> GitHandoffAccess {
        try await checkHandoff(handoff, mode: .locate, expected: nil).access
    }

    func setupAccess(_ handoff: GitHandoff) async throws -> GitFolderAccess {
        let settings = memory.gitDiscovery[handoff.folderID]
        let scope = try await checkHandoff(handoff, mode: .locate, expected: settings?.enabled == true ? settings?.access : nil,
                                          candidates: [handoff.path])
        guard scope.indexed.contains(handoff.path) else {
            throw ActionError("This directory isn’t indexed on both devices. Check the folder’s ignore rules.")
        }
        return scope
    }

    func handoffAccess(_ handoff: GitHandoff, installing: Bool, expected: GitHandoffAccess? = nil) async throws -> GitHandoffAccess {
        try await checkHandoff(handoff, mode: installing ? .install : .verify, expected: expected).access
    }

    func automaticAccess(_ handoff: GitHandoff, installing: Bool = false, expected: GitHandoffAccess?,
                         candidates: [String] = [], forCreation: Bool = false,
                         allowPartialBusy: Bool = false) async throws -> GitFolderAccess {
        try await checkHandoff(handoff, mode: installing ? .install : .verify, expected: expected,
                               automatic: true, candidates: candidates, forCreation: forCreation,
                               allowPartialBusy: allowPartialBusy)
    }

    private enum HandoffMode { case locate, install, verify }

    func checkHandoffExclusions(_ handoff: GitHandoff, expected: GitHandoffAccess, submodules: [String] = []) async throws -> [String] {
        let paths = [handoff.path] + submodules.map { handoff.child($0).path }
        let scope = try await checkHandoff(handoff, mode: .verify, expected: expected, candidates: paths)
        guard scope.indexed == Set(paths) else {
            throw ActionError("This repository or a submodule is no longer indexed on both devices. Check the folder’s ignore rules.")
        }
        return scope.exclusions
    }

    private func checkHandoff(_ handoff: GitHandoff, mode: HandoffMode, expected: GitHandoffAccess?,
                              automatic: Bool = false, candidates: [String] = [], forCreation: Bool = false,
                              allowPartialBusy: Bool = false) async throws -> GitFolderAccess {
        let rule = try automatic ? GitHandoffRule.all : GitHandoffRule(path: handoff.path)
        let local = try connected()
        let folder = handoff.folderID
        guard !folder.isEmpty, let mac = state.myID, mac != handoff.serverID,
              let target = memory.sshTargets[handoff.serverID] else {
            throw ActionError("Set up SSH for the server sharing this folder before using Git handoff.")
        }
        if let expected, expected.target != target {
            throw ActionError("The server’s SSH address changed. Review the connection and set up Git handoff again.")
        }
        _ = try GitHandoffTransport.command(on: target)
        let generation = self.generation
        let result = try await provisioner.withDaemon(on: target, mayAsk: false) { remote in
            async let here = HandoffPeer.read(local, folder: folder, rule: rule, expecting: mac, other: handoff.serverID)
            async let there = HandoffPeer.read(remote, folder: folder, rule: rule, expecting: handoff.serverID, other: mac)
            let (a, b) = try await (here, there)
            let access = GitHandoffAccess(target: target, localRoot: a.root, remoteRoot: b.root)
            if let expected, expected != access {
                throw ActionError("A sync folder moved. Review both locations and set up Git handoff again.")
            }
            try await self.validateSession(handoff, access, generation)
            let includeFiles = GitPathScope.includeTargets(in: a.ignores, localRoot: a.root)
                .union(GitPathScope.includeTargets(in: b.ignores, localRoot: nil))
            let pendingPaths = a.pendingPaths.union(b.pendingPaths)
            let includesPending = !pendingPaths.isEmpty && includeFiles.contains { target in
                pendingPaths.contains { GitPathScope.overlaps(target, with: $0) }
            }
            let folderBusy = a.allBusy || b.allBusy || includesPending
            if automatic && mode == .install {
                // Installing folder-wide .git exclusions requires the whole folder to be quiet.
                guard !folderBusy && pendingPaths.isEmpty else { throw GitHandoffWait() }
            } else if allowPartialBusy {
                guard !folderBusy else { throw GitHandoffWait() }
            } else {
                let requiredPaths = candidates.isEmpty ? [handoff.path] : candidates
                guard !folderBusy, !requiredPaths.contains(where: { target in
                    pendingPaths.contains { GitPathScope.overlaps(target, with: $0) }
                }) else {
                    throw GitHandoffWait()
                }
            }
            // Reuse the event stream during polling. The Git helper also checks both working
            // trees and both .git directories, including files outside Syncthing's index.
            let hasConflict = await self.hasConflict(in: handoff)
            if forCreation {
                async let left = local.treeData(folder, prefix: handoff.path)
                async let right = remote.treeData(folder, prefix: handoff.path)
                let (first, second) = try await (left, right)
                guard try Self.conflictPaths(inJSON: first).isEmpty, try Self.conflictPaths(inJSON: second).isEmpty else {
                    throw ActionError("Resolve this repository’s file conflicts in Activity before creating a checkout.")
                }
            } else if automatic && mode == .install {
                // A new folder-wide rule would hide unresolved Git copies from Activity.
                let paths = try Self.conflictPaths(inJSON: await local.treeData(folder))
                guard !paths.contains(where: { $0.lowercased().split(separator: "/").contains(".git") }) else {
                    throw ActionError("Back up and review the Git conflicts in Activity before enabling automatic handoff.")
                }
            } else if !automatic && (mode != .verify || hasConflict) {
                let tree = try await local.treeData(folder, prefix: handoff.path)
                guard try Self.conflictPaths(inJSON: tree).isEmpty else {
                    throw ActionError("Review the conflicts in this repository in Activity before continuing.")
                }
            }
            let exclusions = GitHandoffRule.commonLiterals(a.ignores, b.ignores)
            var indexed = Set<String>()
            let checkCandidates = allowPartialBusy
                ? candidates.filter { path in !pendingPaths.contains { GitPathScope.overlaps(path, with: $0) } }
                : candidates
            if !checkCandidates.isEmpty {
                try await withThrowingTaskGroup(of: String?.self) { group in
                    var queue = checkCandidates[...]
                    func enqueue() {
                        guard let path = queue.popFirst() else { return }
                        group.addTask {
                            try Task.checkCancellation()
                            async let first = local.isIndexedDirectory(folder: folder, path: path)
                            async let second = remote.isIndexedDirectory(folder: folder, path: path)
                            let (l, r) = try await (first, second)
                            return (l && r) ? path : nil
                        }
                    }
                    for _ in 0..<min(8, checkCandidates.count) { enqueue() }
                    for try await matched in group {
                        if let matched { indexed.insert(matched) }
                        enqueue()
                    }
                }
            }
            let scope = GitFolderAccess(access: access, exclusions: exclusions, indexed: indexed,
                                        localShares: a.otherShares, remoteShares: b.otherShares,
                                        folderBusy: folderBusy, pendingPaths: pendingPaths,
                                        includeFiles: includeFiles)
            if mode == .locate { return scope }
            if mode == .verify {
                guard rule.protects(a.ignores), rule.protects(b.ignores) else {
                    throw ActionError("Git data could sync again. Check the .git exclusions on both devices and set up handoff again.")
                }
                if !automatic {
                    for path in checkCandidates where path != handoff.path {
                        let childRule = try GitHandoffRule(path: path)
                        guard childRule.protects(a.ignores), childRule.protects(b.ignores) else {
                            throw ActionError("Check the .git exclusions for “\(path)” on both devices before syncing its parent.")
                        }
                    }
                }
                return scope
            }

            let localRules = try rule.installing(in: a.ignores)
            let remoteRules = try rule.installing(in: b.ignores)
            guard localRules != nil || remoteRules != nil else { return scope }
            do {
                // Never undo an installed exclusion because the other side went offline.
                // A retry adds only missing rules. No pauses to own or accidentally clear.
                if let remoteRules {
                    try await self.validateSession(handoff, access, generation)
                    try await remote.setIgnores(folder, remoteRules, replacing: b.ignores)
                }
                if let localRules {
                    try await self.validateSession(handoff, access, generation)
                    try await local.setIgnores(folder, localRules, replacing: a.ignores)
                }
                async let onMac = local.ignores(folder)
                async let onServer = remote.ignores(folder)
                let (first, second) = try await (onMac, onServer)
                guard rule.protects(first), rule.protects(second) else {
                    throw ActionError("Syncthing couldn’t confirm both .git exclusions.")
                }
            } catch {
                throw ActionError("\(error.localizedDescription) Keep any .git exclusions in place and retry setup when both devices are ready.")
            }
            return scope
        }
        try validateSession(handoff, result.access, generation)
        gitIncludeFiles[folder] = result.includeFiles
        return result
    }

    func hasConflict(in handoff: GitHandoff) -> Bool {
        memory.knownConflicts[handoff.folderID]?.contains {
            GitPathScope.overlaps(handoff.path, with: $0)
        } == true
    }

    private func validateSession(_ handoff: GitHandoff, _ access: GitHandoffAccess, _ generation: Int) throws {
        try Task.checkCancellation()
        _ = try connected()
        guard self.generation == generation, memory.sshTargets[handoff.serverID] == access.target,
              let folder = state.configuration?.folders.first(where: { $0.id == handoff.folderID }),
              !folder.paused, pauseChanges == 0, memory.pause?.devices.contains(handoff.serverID) != true,
              try HandoffPeer.absolute(folder.path, home: state.status?.tilde ?? "") == access.localRoot else {
            throw ActionError("The sync connection or folder changed. Check both devices and try again.")
        }
    }
}

private struct HandoffPeer: Sendable {
    static let pendingLimit = 500
    static let syncAllowedStates: Set<String> = ["idle", "syncing", "sync-preparing", "sync-waiting"]

    let root: String
    let ignores: IgnoreList
    let otherShares: [String]
    let allBusy: Bool
    let pendingPaths: Set<String>

    static func read(_ client: SyncthingClient, folder id: String, rule: GitHandoffRule, expecting me: DeviceID, other: DeviceID) async throws -> Self {
        async let identity = client.status()
        async let configuration = client.configuration()
        async let connections = client.connections()
        async let progress = client.folderStatus(id)
        async let delivery = client.completion(folder: id, device: other)
        async let ignores = client.ignores(id)
        async let pendingRestart = client.restartRequired()
        let (status, config) = try await (identity, configuration)
        guard status.myID == me else {
            throw ActionError("SSH reached a different Syncthing device. Check the server’s SSH address.")
        }
        guard let folder = config.folders.first(where: { $0.id == id }), folder.type == "sendreceive",
              folder.devices.count == 2, Set(folder.devices.map(\.deviceID)) == [me, other],
              folder.devices.allSatisfy({ $0.encryptionPassword.isEmpty }),
              let peer = config.devices.first(where: { $0.deviceID == other }), !peer.untrusted else {
            throw ActionError("Git handoff needs a two-way folder shared only between this Mac and one trusted server.")
        }
        guard folder.maxConflicts != 0 else {
            throw ActionError("Enable conflict copies on both devices before using Git handoff.")
        }
        let root = try absolute(folder.path, home: status.tilde)
        // An exclusion in this share does nothing for a second share of the same Git data.
        let git = (root + (rule.literal == ".git" ? "" : rule.literal) + "/").lowercased()
        let otherShares = try config.folders.filter { $0.id != id }.map { try absolute($0.path, home: status.tilde) }.sorted()
        for path in otherShares {
            let otherRoot = path.lowercased() + "/"
            guard !git.hasPrefix(otherRoot), !otherRoot.hasPrefix(git) else {
                throw ActionError("Another Syncthing folder overlaps this repository’s Git data. Review the shared folders on both devices.")
            }
        }
        let link = try await connections.connections[other.rawValue]
        let isPaused = folder.paused || peer.paused || link?.paused == true
        guard !isPaused, link?.connected == true else {
            throw ActionError("Connect both devices and resume syncing this folder before using Git handoff.", isConnectionLoss: !isPaused)
        }
        let (sync, sent, rules) = try await (progress, delivery, ignores)
        if try await pendingRestart {
            throw ActionError("Restart Syncthing to apply pending configuration changes before using Git handoff.")
        }
        guard sync.error.isEmpty, sync.watchError.isEmpty, sync.errors == 0, rules.error?.isEmpty != false else {
            throw ActionError("Fix sync errors and check the ignore patterns on both devices before using Git handoff.")
        }
        let fullyIdle = sync.state == "idle" && sync.needItems == 0 && sync.needDeletes == 0 && sync.needBytes == 0 &&
            sync.receiveOnlyTotalItems == 0 && sent.remoteState == "valid" && sent.completion == 100 &&
            sent.needItems == 0 && sent.needDeletes == 0 && sent.needBytes == 0
        if fullyIdle {
            return Self(root: root, ignores: rules, otherShares: otherShares, allBusy: false, pendingPaths: [])
        }
        let localNeedCount = sync.needItems + sync.needDeletes
        let remoteNeedCount = sent.needItems + sent.needDeletes
        guard syncAllowedStates.contains(sync.state),
              sync.receiveOnlyTotalItems == 0,
              sent.remoteState == "valid",
              !(sync.state != "idle" && localNeedCount == 0),
              !(localNeedCount == 0 && sync.needBytes > 0),
              !(remoteNeedCount == 0 && (sent.needBytes > 0 || sent.completion < 100)),
              localNeedCount <= pendingLimit,
              remoteNeedCount <= pendingLimit else {
            return Self(root: root, ignores: rules, otherShares: otherShares, allBusy: true, pendingPaths: [])
        }
        let fetchLimit = pendingLimit + 1
        async let localNeedTask: FolderNeed? = localNeedCount > 0 ? client.need(id, limit: fetchLimit) : nil
        async let remoteNeedTask: [NeededFile]? = remoteNeedCount > 0 ? client.remoteNeed(folder: id, device: other, limit: fetchLimit) : nil
        let (localNeed, remoteNeed) = try await (localNeedTask, remoteNeedTask)
        var pending = Set<String>()
        if let localNeed {
            let items = localNeed.progress + localNeed.queued + localNeed.rest
            guard items.count >= localNeedCount, items.count <= pendingLimit, items.allSatisfy({ !$0.name.isEmpty }) else {
                return Self(root: root, ignores: rules, otherShares: otherShares, allBusy: true, pendingPaths: [])
            }
            for item in items { pending.insert(item.name) }
        }
        if let remoteNeed {
            guard remoteNeed.count >= remoteNeedCount, remoteNeed.count <= pendingLimit, remoteNeed.allSatisfy({ !$0.name.isEmpty }) else {
                return Self(root: root, ignores: rules, otherShares: otherShares, allBusy: true, pendingPaths: [])
            }
            for item in remoteNeed { pending.insert(item.name) }
        }
        return Self(root: root, ignores: rules, otherShares: otherShares, allBusy: false, pendingPaths: pending)
    }

    static func absolute(_ path: String, home: String) throws -> String {
        let expanded = path.hasPrefix("~/") && home.hasPrefix("/") ? home + path.dropFirst() : path
        let components = expanded.split(separator: "/")
        guard expanded.hasPrefix("/"), !components.isEmpty, !components.contains(".."), !components.contains("."),
              expanded.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ActionError("Git handoff needs an absolute sync folder path on both devices.")
        }
        return "/" + components.joined(separator: "/")
    }
}

/// Syncthing takes the first match. Require a non-deletable exclusion of both the
/// directory and its contents before any override, including those in #include files.
public struct GitHandoffRule: Sendable {
    public let literal: String
    static let all = GitHandoffRule(literal: ".git")
    private init(literal: String) { self.literal = literal }

    /// Use only unambiguous, shared literal exclusions for untracked working files.
    /// Complex rules still require byte equality. Never suppress a tracked path.
    static func commonLiterals(_ a: IgnoreList, _ b: IgnoreList) -> [String] {
        func literals(_ list: IgnoreList) -> (exact: Set<String>, folded: Set<String>) {
            var exact = Set<String>(), folded = Set<String>()
            for raw in list.expanded {
                var line = raw
                var insensitive = false
                while line.hasPrefix("(?d)") || line.hasPrefix("(?i)") {
                    insensitive = insensitive || line.hasPrefix("(?i)")
                    line.removeFirst(4)
                }
                if line.hasPrefix("!") { break }
                guard !line.isEmpty, line != ".git",
                      !line.contains(where: { "*?[]{}\\".contains($0) }),
                      line.hasPrefix("/") || !line.contains("/") else { continue }
                if insensitive { folded.insert(line.lowercased()) } else { exact.insert(line) }
            }
            return (exact, folded)
        }
        // macOS folds the expanded pattern to lowercase. Preserve Linux's
        // exact spelling so a different case on the server is still compared.
        let left = literals(a), right = literals(b)
        var common = left.exact.intersection(right.exact).union(left.folded.intersection(right.folded))
        common.formUnion(left.exact.filter { right.folded.contains($0.lowercased()) })
        common.formUnion(right.exact.filter { left.folded.contains($0.lowercased()) })
        return common.sorted()
    }

    public init(path: String) throws {
        let reserved = ["", ".", "..", ".git", ".stfolder", ".stignore", ".stversions"]
        guard path.isEmpty || (path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
            !reserved.contains($0.lowercased()) && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }) && path.rangeOfCharacter(from: CharacterSet(charactersIn: "*?[]{}\\").union(.controlCharacters).union(.newlines)) == nil) else {
            throw ActionError("Choose a repository inside the synced folder with no wildcard or special path components.")
        }
        literal = path.isEmpty ? "/.git" : "/\(path)/.git"
    }

    func protects(_ rules: IgnoreList) -> Bool {
        guard rules.error?.isEmpty != false else { return false }
        var directory = false, contents = false, root = false, rootContents = false
        for expanded in rules.expanded {
            let insensitive = expanded.hasPrefix("(?i)")
            let matcher = insensitive ? String(expanded.dropFirst(4)) : expanded
            if matcher.hasPrefix("!") || matcher.hasPrefix("(?d)") { return false }
            let scoped = insensitive ? literal.lowercased() : literal
            let anyRepo = literal == "/.git" ? ".git" : "**/.git"
            if literal == ".git" {
                if matcher == ".git" { root = true }
                if matcher == ".git/**" { rootContents = true }
                if matcher == "**/.git" { directory = true }
                if matcher == "**/.git/**" { contents = true }
                if root && rootContents && directory && contents { return true }
            } else {
                if matcher == scoped || matcher == anyRepo { directory = true }
                if matcher == scoped + "/**" || matcher == anyRepo + "/**" { contents = true }
                if directory && contents { return true }
            }
        }
        return false
    }

    func installing(in rules: IgnoreList) throws -> [String]? {
        guard rules.error?.isEmpty != false else { throw ActionError("Fix the folder’s ignore patterns before setting up Git handoff.") }
        guard !protects(rules) else { return nil }
        return try protecting(rules.ignore)
    }

    /// Keep handoff protection ahead of user edits, even a new include or exception.
    func protecting(_ patterns: [String]) throws -> [String] {
        var lines = patterns.filter { $0 != literal }
        let index = lines.firstIndex {
            let line = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !line.isEmpty && !line.hasPrefix("//") && !line.hasPrefix("#escape=")
        } ?? lines.endIndex
        for line in lines where line.hasPrefix("#escape=") {
            let escape = line.dropFirst("#escape=".count)
            guard escape.count == 1, !literal.contains(escape) else {
                throw ActionError("The folder’s #escape setting prevents a safe .git exclusion.")
            }
        }
        lines.insert(literal, at: index)
        return lines
    }
}
