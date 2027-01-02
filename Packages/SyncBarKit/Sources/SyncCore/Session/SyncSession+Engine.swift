import EngineKit
import Foundation
import SyncthingKit

// Starting, stopping and looking after the daemon.
extension SyncSession {
    public func existingEngine() async -> ExistingEngine? { await host.existingEngine() }

    public func installEngine() async -> AsyncThrowingStream<InstallStep, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await host.install { step in
                        continuation.yield(step)
                    }
                    expect(.starting, for: 90)
                    continuation.finish()
                } catch {
                    stopExpecting()
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { reason in if case .cancelled = reason { task.cancel() } }
        }
    }

    public func startEngine() async throws {
        guard management != .external else { throw ActionError("This Syncthing is run by something else, so it has to be started there.") }
        try await changing(to: .starting, for: 90) { try await self.host.start(self.management) }
    }

    public func stopEngine() async throws {
        if management == .external {
            guard let client else { return }
            return try await changing(to: .stopping, for: 20) { try await client.shutdown() }
        }
        try await changing(to: .stopping, for: 75) { try await self.host.stop(self.management) }
        phase = .stopped
        publish()
    }

    public func restartEngine() async throws {
        if management == .external {
            guard let client else { throw SyncthingError.notRunning }
            return try await changing(to: .starting, for: 60) { try await client.restart() }
        }
        try await changing(to: .starting, for: 90) { try await self.host.restart(self.management) }
    }

    public func resetIndex() async throws {
        guard management == .standalone else { throw ActionError("The index can only be rebuilt for the Syncthing that SyncBar installed.") }
        try await changing(to: .starting, for: 120) { try await self.host.resetIndex() }
    }

    public func removeEngine() async throws {
        try await changing(to: .stopping, for: 75) { try await self.host.remove() }
        phase = .notInstalled
        engineUpdate = .unknown
        publish()
    }

    /// Moves the daemon's web interface out of the way of whatever took its port.
    public func moveEngineToFreePort() async throws {
        guard management == .standalone else { throw ActionError("Change the port where this Syncthing is managed.") }
        try await changing(to: .starting, for: 90) { _ = try await self.host.moveToFreePort() }
    }

    /// Shows the expected phase while `action` runs, so a wait isn't mistaken for a failure.
    private func changing(to phase: EnginePhase, for seconds: TimeInterval, _ action: () async throws -> Void) async throws {
        let before = self.phase
        expect(phase, for: seconds)
        do {
            try await action()
            lookAgain()
        } catch {
            // Nothing has happened, as far as anyone knows. If something has, that shows soon enough.
            if self.phase == phase { self.phase = before }
            stopExpecting()
            publish()
            throw error
        }
    }

    // MARK: Options

    public func setEngineOptions(_ options: EngineOptions) async throws {
        let client = try connected()
        guard let current = state.configuration.map({ EngineOptions($0.options) }) else { throw SyncthingError.notRunning }
        var patch: [String: JSONValue] = [:]
        if options.globalDiscovery != current.globalDiscovery { patch["globalAnnounceEnabled"] = .bool(options.globalDiscovery) }
        if options.localDiscovery != current.localDiscovery { patch["localAnnounceEnabled"] = .bool(options.localDiscovery) }
        if options.relays != current.relays { patch["relaysEnabled"] = .bool(options.relays) }
        if options.natTraversal != current.natTraversal { patch["natEnabled"] = .bool(options.natTraversal) }
        if options.listenAddresses != current.listenAddresses { patch["listenAddresses"] = .array(options.listenAddresses.map(JSONValue.string)) }
        if options.automaticUpdates != current.automaticUpdates { patch["autoUpgradeIntervalH"] = .int(options.automaticUpdates ? 12 : 0) }
        if options.crashReporting != current.crashReporting { patch["crashReportingEnabled"] = .bool(options.crashReporting) }
        if options.usageReporting != current.usageReporting {
            let version = Int64(state.status?.urVersionMax ?? 3)
            patch["urAccepted"] = .int(options.usageReporting ? version : -1)
            patch["urSeen"] = .int(version)
        }
        if options.limits != current.limits {
            if memory.limitsBeforeSlowMode != nil {
                // Slow mode is on. These are the limits to return to, not the ones to apply now.
                memory.limitsBeforeSlowMode = options.limits
                saveMemory(force: true)
            } else {
                patch["maxRecvKbps"] = .int(Int64(options.limits.download))
                patch["maxSendKbps"] = .int(Int64(options.limits.upload))
                patch["limitBandwidthInLan"] = .bool(options.limits.includeLocalNetwork)
            }
        }
        if !patch.isEmpty { try await client.patchOptions(.object(patch)) }
        try await fetch([.configuration], client)
        publish()
    }

    // MARK: Updates

    public func checkForEngineUpdate() async throws {
        let client = try connected()
        do {
            let info = try await client.upgradeInfo()
            engineUpdate = info.newer || info.majorNewer ? .available(version: info.latest) : .upToDate(checkedAt: .now)
        } catch .rejected(status: 501, _) {
            engineUpdate = .managedElsewhere
        }
        publish()
    }

    public func installEngineUpdate() async throws {
        let client = try connected()
        guard case .available(let version) = engineUpdate else { return }
        engineUpdate = .installing(version: version)
        publish()
        do {
            // It may have updated itself in the meantime. Then it doesn't restart either.
            let isRestarting = try await client.performUpgrade()
            engineUpdate = .upToDate(checkedAt: .now)
            if isRestarting { expect(.starting, for: 120) } else { publish() }
        } catch {
            engineUpdate = .available(version: version)
            publish()
            throw error
        }
    }

    // MARK: Insight

    public func engineLog(lines: Int) async -> String {
        if management == .standalone {
            let text = await host.logTail(lines: lines)
            if !text.isEmpty { return text }
        }
        guard let client, let entries = try? await client.log() else { return "" }
        return entries.suffix(lines).map { entry in
            let time = entry.when?.formatted(.iso8601.year().month().day().dateSeparator(.dash).dateTimeSeparator(.space).time(includingFractionalSeconds: false)) ?? ""
            return [time, entry.level, entry.message].filter { !$0.isEmpty }.joined(separator: " ")
        }.joined(separator: "\n")
    }

    public func diagnostics() async -> String {
        let snapshot = makeSnapshot()
        var lines = [
            "SyncBar \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "development")",
            "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Syncthing \(snapshot.engine.version ?? "unknown"), \(snapshot.engine.management), \(snapshot.engine.phase)",
            "Status: \(snapshot.headline)",
            "",
        ]
        for server in snapshot.servers {
            lines.append("Server \(server.id.short): \(describe(server.link)), addresses \(server.addresses.map { $0 == "dynamic" ? "dynamic" : "fixed" }.joined(separator: ", ")), Syncthing \(server.clientVersion ?? "unknown")")
        }
        for (index, folder) in snapshot.folders.enumerated() {
            lines.append("Folder \(index + 1): \(folder.state), \(folder.direction.rawValue), \(Format.bytes(folder.totalBytes)), \(folder.totalFiles) files, needs \(Format.bytes(folder.neededBytes)), sends \(Format.bytes(folder.outgoingBytes)), \(folder.failedItems) failed")
        }
        for problem in snapshot.problems { lines.append("Problem: \(problem.id.split(separator: ":").first ?? "")") }
        lines += ["", "Log:", await engineLog(lines: 150)]
        let hosts = memory.sshTargets.values.map { String($0.destination.split(separator: "@").last ?? "") } + [settings.ownEngine?.endpoint?.url.host() ?? ""]
        let secrets = [settings.ownEngine?.endpoint?.apiKey ?? ""] + memory.formerPasswords.values + memory.formerFolders.values
        return Redactor(state: state, home: home, hosts: hosts, secrets: secrets).redact(lines.joined(separator: "\n"))
    }

    private func describe(_ link: Server.Link) -> String {
        switch link {
        case .connected(let connection): "connected over \(connection.transport.rawValue)\(connection.isLocal ? " (local)" : "")"
        case .connecting: "connecting"
        case .offline(let reason): "offline (\(String(describing: reason).prefix { $0 != "(" }))"
        case .paused: "paused"
        }
    }
}

/// Removes what shouldn't be shared from text meant for a bug report, where anybody can read it.
struct Redactor: Sendable {
    private var replacements: [(pattern: String, template: String)] = []

    /// - Parameters:
    ///   - hosts: names of servers that don't show up in Syncthing's configuration.
    ///   - secrets: keys, passwords and places that don't either.
    init(state: DaemonState, home: URL, hosts: [String] = [], secrets others: [String] = []) {
        var secrets: [(text: String, replacement: String)] = [(NSHomeDirectory(), "~"), (NSUserName(), "<user>")] + others.map { ($0, "<secret>") }
        if let key = try? SyncthingConfigFile(home: home).apiKey, key.count > 5 { secrets.append((key, "<API key>")) }
        for device in state.configuration?.devices ?? [] {
            secrets.append((device.deviceID.rawValue, device.deviceID.short + "-…"))
            secrets.append((device.name, "<\(device.deviceID.short)>"))
            for address in device.addresses where address != "dynamic" { secrets.append((URLComponents(string: address)?.host ?? "", "<server address>")) }
        }
        for (index, folder) in (state.configuration?.folders ?? []).enumerated() {
            // The settings may say “~/Taxes/” where the log has “/Users/me/Taxes”.
            let path = folder.path.count > 1 && folder.path.hasSuffix("/") ? String(folder.path.dropLast()) : folder.path
            let expanded = path.hasPrefix("~/") ? (state.status?.tilde ?? NSHomeDirectory()) + path.dropFirst() : path
            secrets += [path, expanded, folder.label].map { ($0, "<folder \(index + 1)>") } + folder.devices.map { ($0.encryptionPassword, "<secret>") }
        }
        secrets += hosts.map { ($0, "<server address>") }
        // Longer ones first, or a folder in another one would still show its name. And only whole words, so that a
        // server called “pi” doesn't tear others apart.
        replacements = secrets.filter { $0.text.count > 1 }.sorted { $0.text.count > $1.text.count }.map { text, replacement in
            ("(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: text) + "(?![\\p{L}\\p{N}])", NSRegularExpression.escapedTemplate(for: replacement))
        }
    }

    func redact(_ text: String) -> String {
        var text = replacements.reduce(text) { $0.replacingOccurrences(of: $1.pattern, with: $1.template, options: .regularExpression) }
        // Devices and folders that this Mac doesn't know can have names, too.
        text.replace(/\b(label|name)=(?!"?<)("(?:[^"\\]|\\.)*"|[^\s\)]+)/) { "\($0.1)=<name>" }
        // Addresses of others show up in the log.
        text.replace(/(?:[0-9A-Fa-f]{0,4}:){2,7}(?:\d{1,3}(?:\.\d{1,3}){3}|[0-9A-Fa-f]{0,4})/) { match in
            var address = in6_addr()
            let isAddress = inet_pton(AF_INET6, String(match.0), &address) == 1 // Times look similar.
            return isAddress && !["::", "::1"].contains(match.0) ? "<IPv6 address>" : String(match.0)
        }
        text.replace(/\b(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})\b/) { match in
            ["127", "0"].contains(match.1) ? String(match.0) : "\(match.1).x.x.x"
        }
        // Any other full device ID.
        text.replace(/\b([A-Z2-7]{7})(-[A-Z2-7]{7}){7}\b/) { "\($0.1)-…" }
        return text
    }
}

/// A failure this app explains itself.
public struct ActionError: LocalizedError, Sendable, Equatable {
    public var message: String
    let retryable: Bool
    /// See `isServerUnreachable`.
    let isConnectionLoss: Bool
    public init(_ message: String, retryable: Bool = false, isConnectionLoss: Bool = false) {
        self.message = message
        self.retryable = retryable
        self.isConnectionLoss = isConnectionLoss
    }
    public var errorDescription: String? { message }
}
