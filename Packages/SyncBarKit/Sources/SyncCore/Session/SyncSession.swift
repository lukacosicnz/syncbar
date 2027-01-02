import EngineKit
import Foundation
import SyncthingKit

/// The live link to the daemon: finds it, follows its events, samples its counters, applies the app's
/// policies, and publishes one `SyncSnapshot` after another.
///
/// The daemon runs without us and can appear, restart, move to another port or disappear at any time.
/// Nothing here assumes otherwise: every round starts by reading Syncthing's configuration file again.
public actor SyncSession: SyncService {
    let host: any DaemonHost
    let provisioner: any ServerProvisioner
    private let store: SessionStore
    private let watchesSystem: Bool

    // What we know
    var state = DaemonState()
    var settings = AppSettings()
    var memory: SessionMemory
    var gitChecks: [GitHandoff.ID: GitHandoffStatus] = [:]
    var gitEpochs: [GitHandoff.ID: Int] = [:]
    var gitRetryAfter: [GitHandoff.ID: Date] = [:]
    var gitIncludeFiles: [String: Set<String>] = [:]
    var gitAutomation: [String: GitHandoffAutomation] = [:]
    var gitScans: [String: Date] = [:]
    var gitBusy: Set<String> = []
    var gitBatchFolders: Set<String> = []
    var gitBackgroundBusy: Set<String> = []
    var gitBackgroundFolders: Set<String> = []
    var gitBackgroundWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    var gitSetupEpoch = 0
    var gitDigests: [String: (local: GitDigestCache, remote: GitDigestCache)] = [:]
    var gitFailures: [String: (count: Int, retry: Date)] = [:]
    var gitWait: Task<Void, Never>?
    var gitWakeRequested = false
    var lastGitLoopAt = Date.distantPast
    var runGitHandoff: GitHandoffPeer.Runner = GitHandoffTransport.run
    var runGitFramed: GitHandoffPeer.FramedRunner = GitHandoffTransport.runFramed
    var runGitStream: GitHandoffPeer.StreamRunner = GitHandoffTransport.stream
    var phase = EnginePhase.checking
    var management = EngineInfo.Management.standalone
    /// Where the daemon we talk to keeps its configuration. Another setup may use a place of its own.
    private(set) var home: URL
    private var program: URL?
    var engineUpdate = EngineUpdate.unknown
    private(set) var client: SyncthingClient?
    private var installedVersion: String?
    private var conditions = SystemConditions()

    // What we derive
    private var rates = RateMeter()
    private var deviceRates: [String: RateMeter] = [:]
    private var uploads = UploadEstimator()
    var standstills = StandstillDetector()
    /// How often a stuck delivery on an SSH-accessible server is re-checked while it stays stuck.
    var stuckRecheckInterval: TimeInterval = 30
    /// How long to wait before trying SSH again after a standstill check failed.
    var stuckFailureBackoff: TimeInterval = 600
    /// Last SSH check for each stuck delivery, so we don't re-probe on every tick or flash a false warning.
    var remoteChecks: [Delivery: (hold: RemoteHold, at: Date)] = [:]
    /// Ongoing SSH checks for stuck deliveries, at most one per server.
    var stuckProbes: [DeviceID: Task<Void, Never>] = [:]
    /// When an SSH standstill check last failed for a server, to avoid locking ourselves out on auth or network errors.
    var stuckProbeFailedAt: [DeviceID: Date] = [:]
    /// What to do with the version of a file that lost.
    var discard: @Sendable (URL) throws -> URL? = FolderFiles.moveToTrash
    /// How long a server may take to confirm a folder.
    var answerTime: TimeInterval = 15
    private var uploadRemaining: [DeviceID: Int64] = [:]
    private var job = JobTracker()
    /// Servers that took part in it.
    private var partners: Set<DeviceID> = []
    private var report = JobTracker.Report()
    private var smoother = StatusSmoother()
    var policy = AutoPausePolicy()
    private var settlesAt = Date.distantPast
    /// When to try the next time whether this Mac has been approved.
    private var approvalRetry: (at: Date, interval: TimeInterval)?

    // Bookkeeping
    /// What the user just asked for, so the wait for it isn't reported as a failure.
    private var expectation: (phase: EnginePhase, until: Date)?
    /// Pausing several servers takes several requests. Policies wait until all are done.
    var pauseChanges = 0
    /// What to show for servers in the meantime, instead of every step in between.
    var heldLinks: [DeviceID: Server.Link] = [:]
    /// Servers that are paused for a moment, only to make them connect again.
    var redialing: Set<DeviceID> = []
    /// Some server couldn't be paused. An automatic pause is then tried again.
    var isPauseIncomplete = false
    private var isApplyingPolicies = false, owesPolicies = false
    /// See `inTurn`.
    private var isChanging = false, waitingChanges: [CheckedContinuation<Void, Never>] = []
    private(set) var isQuitting = false
    /// Counts the Syncthings this session has been pointed at. What an earlier one still has to say doesn't matter.
    var generation = 0
    private var stateGeneration = 0
    private var eventWait: Task<Result<[SyncthingEvent], SyncthingError>, Never>?
    /// Counts what Syncthing has been asked, and says which question each part of the state answers.
    private var questions = 0, answered: [String: Int] = [:]
    /// Events were lost, so everything has to be read again.
    private var hasMissedEvents = false
    private var reloadedAt = Date.distantPast
    private var unresponsiveSince: Date?
    private var isAttentive = false
    private var loops: [Task<Void, Never>] = []
    private var subscribers: [UUID: AsyncStream<SyncSnapshot>.Continuation] = [:]
    private var published: SyncSnapshot?
    private var recheck: Task<Void, Never>?
    private var connectionWait: Task<Void, Never>?
    private var samplerWait: Task<Void, Never>?
    var meshing: Task<Void, Never>?
    var separating: Task<Void, Never>?
    /// When the servers were last told to stop sharing something, and since when they had been connected then.
    var separated: [DeviceID: (at: Date, connection: Date?)] = [:]
    /// Last scanned folder index state per folder, so unchanged folders skip `/rest/db/browse`.
    var conflictScans: [String: ConflictScan] = [:]
    private var savedAt = Date.distantPast
    private var savedMemory: SessionMemory?
    /// The newest item that has been saved.
    private var savedActivity: String?
    private var sleepBlocker = SleepBlocker()

    /// - Parameters:
    ///   - memoryFile: where to keep what must survive a relaunch; `nil` for tests.
    ///   - watchesSystem: react to power, network and sleep.
    public init(host: any DaemonHost, provisioner: any ServerProvisioner, memoryFile: URL?, watchesSystem: Bool = true) {
        self.host = host
        self.provisioner = provisioner
        self.watchesSystem = watchesSystem
        home = host.home
        store = SessionStore(file: memoryFile)
        memory = store.load()
        state.activity = store.loadActivity()
        savedActivity = state.newestActivityID
    }

    // MARK: Following

    public func snapshots() -> AsyncStream<SyncSnapshot> {
        let (stream, continuation) = AsyncStream.makeStream(of: SyncSnapshot.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.unsubscribe(id) } }
        if let published { continuation.yield(published) }
        if loops.isEmpty { begin() }
        return stream
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    private func begin() {
        loops = [
            Task { [weak self, host] in
                await host.prepare()
                await self?.followDaemon()
            },
            Task { [weak self] in await self?.sample() },
            Task { [weak self] in await self?.runPolicies() },
            Task { [weak self] in
                while !Task.isCancelled {
                    await self?.waitForNextGitCheck()
                    guard !Task.isCancelled else { return }
                    await self?.checkGitHandoffs()
                }
            },
        ]
        if watchesSystem {
            loops.append(Task { [weak self] in
                let monitor = await SystemMonitor()
                for await event in await monitor.events() { await self?.handle(event) }
            })
        }
    }

    /// Stops all background work. For tests; the app simply exits.
    public func end() {
        for loop in loops { loop.cancel() }
        loops = []
        recheck?.cancel()
        connectionWait?.cancel()
        samplerWait?.cancel()
        gitWait?.cancel()
        for waiters in gitBackgroundWaiters.values {
            for waiter in waiters { waiter.resume() }
        }
        gitBackgroundWaiters = [:]
        meshing?.cancel()
        separating?.cancel()
        for task in stuckProbes.values { task.cancel() }
        stuckProbes = [:]
        for subscriber in subscribers.values { subscriber.finish() }
        subscribers = [:]
        sleepBlocker.set(false)
        saveMemory(force: true)
        let provisioner = self.provisioner
        Task {
            await GitHandoffTransport.closeConnections()
            await provisioner.closeConnections()
        }
    }

    // MARK: Finding and following the daemon

    private func followDaemon() async {
        while !Task.isCancelled {
            var delay = 1.0
            let generation = generation
            do throws(SyncthingError) {
                let client = try await locate()
                let last = try await connect(client, generation)
                try await followEvents(client, generation, after: last)
                // Only returns when the daemon has restarted, or when it's about another one now: go round again at once.
                delay = 0.1
            } catch {
                guard !Task.isCancelled else { return }
                if generation != self.generation { continue }
                await lost(because: error)
                if generation != self.generation { continue }
                // Quick while something is about to change, relaxed when it was stopped on purpose.
                delay = switch phase {
                case .starting, .stopping, .checking: 0.5
                case .stopped, .notInstalled: isAttentive ? 1.5 : 4
                default: 2.5
                }
            }
            connectionWait = Task { try? await Task.sleep(for: .seconds(delay)) }
            await connectionWait?.value
        }
    }

    /// Looks again right away instead of waiting out the retry delay.
    func lookAgain() { connectionWait?.cancel() }

    /// Reads where the daemon listens. Done before every attempt, so a changed port or a regenerated API
    /// key is picked up without anyone having to tell us.
    private func locate() async throws(SyncthingError) -> SyncthingClient {
        if let own = settings.ownEngine {
            management = .external
            program = nil
            guard let endpoint = own.endpoint else { throw .transport("The address isn’t valid.") }
            client = SyncthingClient(endpoint: endpoint)
        } else {
            management = .standalone
            home = host.home
            if !(await host.isInstalled()), let other = await host.existingEngine() {
                home = other.home
                if case .launchAgent(let label, _) = other.manager { management = .launchAgent(label: label) }
            }
            program = await host.program(management)
            do {
                let file = try SyncthingConfigFile(home: home)
                guard let endpoint = file.endpoint else { throw SyncthingError.transport("Syncthing’s web interface is turned off, and SyncBar needs it to talk to Syncthing.") }
                client = SyncthingClient(endpoint: endpoint)
            } catch let error as SyncthingError {
                throw error
            } catch {
                client = nil
                throw .notRunning
            }
        }
        guard let client else { throw .notRunning }
        return client
    }

    /// - Returns: the last event that is taken care of.
    private func connect(_ client: SyncthingClient, _ generation: Int) async throws(SyncthingError) -> Int {
        let status = try await client.status()
        guard generation == self.generation else { return 0 }
        if stateGeneration != generation {
            (state, stateGeneration) = (DaemonState(), generation)
            resetStuckProbes()
            conflictScans = [:]
        }
        let isNewRun = status.startTime != state.status?.startTime
        state.status = status
        if isNewRun {
            // Counters, event numbers and dial results all start over.
            rates.reset()
            deviceRates = [:]
            state.present = []
            uploads.reset()
            job.reset()
            conflictScans = [:]
            // For a daemon that has been running for a while, what it says now is what it knows.
            settle(for: max(3, 25 - Double(status.uptime)))
        }
        state.version = try await client.version().version
        // Syncthing updates itself, too.
        if case .available(let version) = engineUpdate, version == state.version { engineUpdate = .upToDate(checkedAt: .now) }
        if management != .external, !(await isUnderOurControl()) {
            management = .external
            program = nil
        }
        // The daemon has been buffering for us, even while the app was closed. Asked for before the current state, so
        // that nothing gets lost in between.
        let earlier = try await client.events(since: 0, timeout: 0)
        try await reload(client)
        guard generation == self.generation else { return 0 }
        // These only add to the activity list.
        for event in earlier {
            _ = state.apply(event, isReplay: true)
            noteDiskChange(event, isReplay: true)
        }
        unresponsiveSince = nil
        expectation = nil
        phase = .running
        installedVersion = state.version
        // A daemon that started by itself (login, crash) may not know what we wanted last time.
        await applyPolicies()
        publish()
        return earlier.last?.id ?? 0
    }

    /// Whether launchd runs the daemon that answers. Otherwise someone started it by hand, and stopping the
    /// launch agent would achieve nothing.
    private func isUnderOurControl() async -> Bool {
        switch await host.status(management) {
        case .running: true
        // Either just recovered, or ours can't start because another copy has its configuration open.
        case .failing: await host.diagnosis() != .lockedByAnotherInstance
        case .notInstalled, .notLoaded, .idle, .blocked: false
        }
    }

    private func followEvents(_ client: SyncthingClient, _ generation: Int, after last: Int) async throws(SyncthingError) {
        var last = last
        while !Task.isCancelled, generation == self.generation {
            let events = try await nextEvents(client, since: last)
            guard generation == self.generation else { return }
            noteAnswer()
            guard let first = events.first else {
                // Silence is normal, but it is also what a restarted daemon sounds like: it counts from one
                // again and would keep us waiting for a number it won't reach for hours.
                let status = try await client.status()
                if status.startTime != state.status?.startTime { return }
                state.status = status
                if hasMissedEvents { try await reload(client) }
                publish()
                continue
            }
            if first.id <= last { return }

            if first.id > last + 1 { hasMissedEvents = true }
            var refresh: Set<DaemonState.Refresh> = []
            var settledFolders: Set<String> = []
            for event in events {
                refresh.formUnion(state.apply(event))
                noteNews(event)
                noteDiskChange(event)
                switch event.payload {
                case .folderState(let folder, let to, _) where to == "idle":
                    settledFolders.insert(folder)
                case .folderCompletion(let folder, _, let value)
                    where value.remoteState == "valid" && value.needItems == 0 && value.needDeletes == 0 && value.needBytes == 0 && value.completion == 100:
                    settledFolders.insert(folder)
                default: break
                }
                last = event.id
            }
            // When thousands of small files go through, reading everything takes long enough to miss even more.
            if hasMissedEvents, Date.now.timeIntervalSince(reloadedAt) > 15 {
                refresh = [.everything]
                invalidateGitChecks()
            }
            try await fetch(refresh, client)
            recalculate()
            publish()
            if !settledFolders.isEmpty { noteGitFoldersSettled(settledFolders) }
            // During a busy sync the next batch is always ready. A short breath lets several events travel
            // together and keeps both processes cool.
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    private func nextEvents(_ client: SyncthingClient, since last: Int) async throws(SyncthingError) -> [SyncthingEvent] {
        let wait = Task { () -> Result<[SyncthingEvent], SyncthingError> in
            do throws(SyncthingError) { return .success(try await client.events(since: last, timeout: 25)) } catch { return .failure(error) }
        }
        eventWait = wait
        return try await withTaskCancellationHandler { await wait.value } onCancel: { wait.cancel() }.get()
    }

    /// Whatever was supposed to happen to the daemon is over or never happened: it's still there.
    private func noteAnswer() {
        guard phase != .running, expectation.map({ $0.until < .now }) ?? true else { return }
        expectation = nil
        phase = .running
    }

    private func lost(because error: SyncthingError) async {
        state.connections = [:]
        state.downloads = [:]
        state.scanProgress = [:]
        rates.reset()
        deviceRates = [:]
        uploadRemaining = [:]
        report = JobTracker.Report()
        standstills.reset()
        resetStuckProbes()
        conflictScans = [:]
        phase = await explain(error)
        // What a stopped daemon has reported can't be asked for again.
        if state.newestActivityID != savedActivity { saveMemory(force: true) }
        if installedVersion == nil { installedVersion = await host.installedVersion() }
        publish()
    }

    /// Turns "couldn't talk to it" into what is actually going on.
    private func explain(_ error: SyncthingError) async -> EnginePhase {
        switch error {
        case .unauthorized:
            // Only settings from earlier are left here, and somebody else's Syncthing answers on their port.
            if settings.ownEngine == nil, management == .standalone, !(await host.isInstalled()) { return .notInstalled }
            // Another Syncthing may have our port, such as the one of somebody else who uses this Mac.
            if settings.ownEngine == nil, case .failing = await host.status(management), case .portInUse(let port) = await host.diagnosis() { return .failed(.portInUse(port)) }
            return .failed(.accessDenied)
        case .notSyncthing: return .failed(management == .external ? .notSyncthing : .portInUse(client?.endpoint.port ?? 8384))
        case .migratingDatabase: return .starting
        case .hostCheckFailed, .undecodable: return .failed(.other(error.localizedDescription))
        case .transport(let message) where client == nil: return .failed(.other(message))
        case .notRunning, .timedOut, .transport, .rejected: break
        }

        let now = Date.now
        if let own = settings.ownEngine {
            return expectation?.phase == .stopping ? .stopped : .failed(.unreachable(own.address))
        }

        let status = await host.status(management)
        let expected = expectation.flatMap { now < $0.until ? $0.phase : nil }
        if case .running = status {} else { unresponsiveSince = nil }

        switch status {
        case .notInstalled:
            // A leftover configuration without anything to run it still needs setting up.
            return expected == .starting ? .starting : .notInstalled
        case .blocked: return .failed(.blockedInSystemSettings)
        case .notLoaded, .idle: return expected == .starting ? .starting : .stopped
        case .running:
            if expected == .stopping { return .stopping }
            let since = unresponsiveSince ?? now
            unresponsiveSince = since
            // Opening a large database can take a while, a minute of silence is something else.
            return now.timeIntervalSince(since) > 60 ? .failed(.notResponding) : .starting
        case .failing:
            switch await host.diagnosis() {
            case .portInUse(let port): return .failed(.portInUse(port))
            case .lockedByAnotherInstance: return .failed(.lockedByAnotherInstance)
            case .configurationInvalid(let detail): return .failed(.configurationInvalid(detail))
            case .configurationTooNew: return .failed(.configurationTooNew)
            case .other(let line): return .failed(.keepsCrashing(lastLine: line))
            case nil:
                if expected == .starting { return .starting }
                if management == .standalone, let problem = await host.binaryProblem() { return .failed(.binaryDamaged(problem)) }
                return .failed(.keepsCrashing(lastLine: nil))
            }
        }
    }

    func expect(_ phase: EnginePhase, for seconds: TimeInterval) {
        expectation = (phase, .now + seconds)
        self.phase = phase
        publish()
        lookAgain()
    }

    func stopExpecting() {
        expectation = nil
        lookAgain()
    }

    // MARK: Fetching

    private func ask() -> Int {
        questions += 1
        return questions
    }

    /// Whether this is still the daemon in use. What was asked of the one before must not be mistaken for its word.
    private func isCurrent(_ client: SyncthingClient) -> Bool { client.endpoint == self.client?.endpoint }

    /// Actions, events and the sampler ask for the same things at the same time, and an older answer can arrive last.
    /// It must not replace what a newer one has said.
    private func isNews(_ subject: String, _ question: Int, _ client: SyncthingClient) -> Bool {
        if !isCurrent(client) || question < answered[subject] ?? 0 { return false }
        answered[subject] = question
        return true
    }

    /// The same goes for answers that were on their way when an event said something newer.
    private func noteNews(_ event: SyncthingEvent) {
        switch event.payload {
        case .folderState(let folder, _, _): answered["state \(folder)"] = ask()
        case .folderSummary(let folder, _): answered["folder \(folder)"] = ask()
        case .folderCompletion(let folder, let device, _): answered["completion \(folder) \(device)"] = ask()
        default: break
        }
    }

    /// Reads everything. Status calls are the expensive part for Syncthing, so they run a few at a time.
    private func reload(_ client: SyncthingClient) async throws(SyncthingError) {
        _ = try await fetchConfiguration(client)
        try await fetchConnections(client)
        try await fetchPending(client)
        try await fetchStatistics(client)
        if let discovered = try? await client.discovery() { state.discovered = discovered }
        state.needsRestart = (try? await client.restartRequired()) ?? false
        try await fetchFolders((state.configuration?.folders ?? []).filter { !$0.paused }.map(\.id), client)
        (hasMissedEvents, reloadedAt) = (false, .now)
        recalculate()
    }

    func fetch(_ refresh: Set<DaemonState.Refresh>, _ client: SyncthingClient) async throws(SyncthingError) {
        if refresh.isEmpty || !isCurrent(client) { return }
        if refresh.contains(.everything) { return try await reload(client) }
        var folders = Set<String>()
        for item in refresh { if case .folder(let id) = item { folders.insert(id) } }
        if refresh.contains(.configuration) {
            for item in try await fetchConfiguration(client) { if case .folder(let id) = item { folders.insert(id) } }
            state.needsRestart = (try? await client.restartRequired()) ?? false
        }
        if refresh.contains(.connections) || refresh.contains(.configuration) { try await fetchConnections(client) }
        if refresh.contains(.pending) { try await fetchPending(client) }
        if refresh.contains(.statistics) || refresh.contains(.configuration) { try await fetchStatistics(client) }
        try await fetchFolders(Array(folders), client)
        for item in refresh { if case .overlap(let id) = item, !folders.contains(id) { await compareNeeds(id, client) } }
        for item in refresh {
            guard case .fileErrors(let id) = item, let errors = try? await client.folderErrors(id) else { continue }
            state.fileErrors[id] = errors
            state.folders[id]?.errors = errors.count
        }
        state.noteLeftovers()
    }

    private func fetchConfiguration(_ client: SyncthingClient) async throws(SyncthingError) -> Set<DaemonState.Refresh> {
        let question = ask(), configuration = try await client.configuration()
        return isNews("configuration", question, client) ? state.adopt(configuration) : []
    }
    private func fetchConnections(_ client: SyncthingClient) async throws(SyncthingError) {
        let question = ask(), connections = try await client.connections()
        if isNews("connections", question, client) { take(connections) }
    }
    private func fetchPending(_ client: SyncthingClient) async throws(SyncthingError) {
        state.pendingDevices = try await client.pendingDevices()
        state.pendingFolders = try await client.pendingFolders()
    }
    private func fetchStatistics(_ client: SyncthingClient) async throws(SyncthingError) {
        state.deviceStatistics = try await client.deviceStatistics()
        state.folderStatistics = try await client.folderStatistics()
    }

    private struct FolderFacts: Sendable {
        var id: String
        var status: FolderStatus?
        var completion: [DeviceID: Completion] = [:]
        var errors: [FileError]?
    }

    private func fetchFolders(_ ids: [String], _ client: SyncthingClient) async throws(SyncthingError) {
        guard let configuration = state.configuration, let me = state.myID else { return }
        let wanted = configuration.folders.filter { ids.contains($0.id) }, question = ask()
        var facts: [FolderFacts] = []
        await withTaskGroup(of: FolderFacts.self) { group in
            var queue = wanted[...]
            func addNext() {
                guard let folder = queue.popFirst() else { return }
                let peers = folder.devices.map(\.deviceID).filter { $0 != me }
                group.addTask {
                    var facts = FolderFacts(id: folder.id)
                    // One folder failing to answer (just removed, say) must not hide the others.
                    facts.status = try? await client.folderStatus(folder.id)
                    for peer in peers { facts.completion[peer] = try? await client.completion(folder: folder.id, device: peer) }
                    if let status = facts.status, status.errors > 0 { facts.errors = try? await client.folderErrors(folder.id) }
                    return facts
                }
            }
            for _ in 0..<4 { addNext() }
            for await result in group {
                facts.append(result)
                addNext()
            }
        }
        for fact in facts {
            // The folder may be gone by now, or shared with others.
            guard let folder = state.configuration?.folders.first(where: { $0.id == fact.id }) else { continue }
            // Where no answer came, the last one still counts.
            if var status = fact.status, isNews("folder \(fact.id)", question, client) {
                // The numbers are good, but it has gone on to something else.
                if !isNews("state \(fact.id)", question, client), let known = state.folders[fact.id] {
                    (status.state, status.stateChanged, status.error) = (known.state, known.stateChanged, known.error)
                }
                state.folders[fact.id] = status
                state.fileErrors[fact.id] = fact.errors
            }
            let members = Set(folder.devices.map(\.deviceID)), news = fact.completion.filter { isNews("completion \(fact.id) \($0.key)", question, client) }
            state.completion[fact.id] = (state.completion[fact.id] ?? [:]).merging(news) { $1 }.filter { members.contains($0.key) }
        }
        state.noteConnections(at: .now)
        for fact in facts { await compareNeeds(fact.id, client) }
        if facts.contains(where: { $0.status == nil }) { _ = try await client.status() } // Throws if the daemon itself is gone.
    }

    /// Finds out which of the things that servers need this Mac doesn't have either.
    private func compareNeeds(_ folder: String, _ client: SyncthingClient) async {
        // The last result counts until the new one is complete. Otherwise the numbers would jump back and forth.
        let found = await overlaps(in: folder, client)
        state.overlaps = state.overlaps.filter { $0.key.folder != folder }.merging(found) { $1 }
    }

    private func overlaps(in folder: String, _ client: SyncthingClient) async -> [Delivery: Amount] {
        // Long lists aren't worth the effort. They change faster than they could be read.
        let limit = 500
        guard state.mayOverlap(folder), let own = state.folders[folder]?.need.items, own <= limit, let need = try? await client.need(folder, limit: limit) else { return [:] }
        let names = Set((need.progress + need.queued + need.rest).map(\.name))
        var found: [Delivery: Amount] = [:]
        for (device, completion) in state.completion[folder] ?? [:] where (1...limit).contains(completion.need.items) {
            guard let theirs = try? await client.remoteNeed(folder: folder, device: device, limit: limit) else { continue }
            let both = theirs.filter { names.contains($0.name) }
            found[Delivery(folder: folder, server: device)] = Amount(items: both.count, deletions: both.count(where: \.deleted), bytes: both.reduce(0) { $0 + ($1.deleted ? 0 : $1.size) })
        }
        return found
    }

    // MARK: Sampling

    private func sample() async {
        var round = 0
        while !Task.isCancelled {
            if phase == .running, let client {
                let question = ask()
                if let connections = try? await client.connections(), phase == .running, isNews("connections", question, client) { take(connections) }
                // Dial results explain why a server is unreachable, and aren't announced by any event.
                if state.peers.contains(where: { !$0.paused && !state.isConnected($0.deviceID) }), round % 3 == 0, let status = try? await client.status(), status.startTime == state.status?.startTime {
                    state.status = status
                    if let discovered = try? await client.discovery() { state.discovered = discovered }
                    try? await fetchStatistics(client)
                }
                // Between summaries, only the folder itself knows how far a big file has got.
                let syncing = state.folders.filter { $0.value.state == "syncing" }.map(\.key)
                if !syncing.isEmpty, round % 2 == 0 { try? await fetchFolders(syncing, client) }
                let unknown = state.unknownFolders
                if !unknown.isEmpty { try? await fetchFolders(unknown, client) }
                recalculate()
                await retryApprovals()
                finishSeparating()
            }
            publish()
            round += 1
            let isBusy = report.isActive || rates.download + rates.upload > 1000
            let interval: Double = phase != .running ? 5 : isAttentive ? 1 : isBusy ? 2 : 10
            samplerWait = Task { try? await Task.sleep(for: .seconds(interval)) }
            await samplerWait?.value
        }
    }

    /// Syncthing waits for minutes before it tries a server again that has turned it away. Somebody who's looking at
    /// that has probably just approved this Mac there and wants to see it work.
    private func retryApprovals() async {
        let waiting = (published?.servers ?? []).filter { $0.link == .offline(.notAccepted) }.map(\.id)
        guard isAttentive, !waiting.isEmpty else {
            approvalRetry = nil
            return
        }
        guard let retry = approvalRetry else {
            approvalRetry = (at: .now + 10, interval: 10)
            return
        }
        guard retry.at <= .now else { return }
        let interval = min(120, retry.interval * 1.5)
        approvalRetry = (at: .now + interval, interval: interval)
        for id in waiting { try? await redial(id) }
    }

    private func take(_ new: Connections) {
        let now = Date.now
        state.connections = new.connections
        let work = state.workload()
        rates.add(received: new.total.inBytesTotal, sent: new.total.outBytesTotal, at: now, isWorking: work.items > 0)
        for (id, connection) in new.connections where connection.connected {
            deviceRates[id, default: RateMeter()].add(received: connection.inBytesTotal, sent: connection.outBytesTotal, at: now,
                                                      isWorking: work.partners.contains(DeviceID(trusted: id)))
        }
        for id in deviceRates.keys where new.connections[id]?.connected != true { deviceRates[id] = nil }
        memory.traffic.record(run: state.run, startedAt: state.status?.startTime, received: new.total.inBytesTotal, sent: new.total.outBytesTotal, at: now)
        if new.connections.values.contains(where: \.connected) { settlesAt = min(settlesAt, now + 10) }
        saveMemory()
    }

    /// Derives remaining work, progress and time left from the latest facts.
    func recalculate() {
        let now = Date.now
        state.noteConnections(at: now)
        state.noteLeftovers()
        let detected = standstills.update(state.deliveries(), sent: Dictionary(uniqueKeysWithValues: state.peers.map { ($0.deviceID, state.connections[$0.deviceID.rawValue]?.outBytesTotal ?? 0) }), at: now)
        updateStuck(detected, at: now)
        let work = state.workload()
        uploadRemaining = [:]
        uploads.forget(except: Set(state.peers.map(\.deviceID.rawValue)))
        for peer in state.peers {
            let need = work.upload[peer.deviceID] ?? 0
            let sent = state.connections[peer.deviceID.rawValue]?.outBytesTotal ?? 0
            let remaining = uploads.remaining(for: peer.deviceID.rawValue, need: need, sent: sent, at: .now)
            if remaining > 0 { uploadRemaining[peer.deviceID] = remaining }
        }
        var lanes = ["download": JobTracker.Lane(bytes: work.download, rate: rates.download)]
        for (server, bytes) in uploadRemaining { lanes[server.rawValue] = JobTracker.Lane(bytes: bytes, rate: deviceRates[server.rawValue]?.upload ?? 0) }
        if work.items > 0 { partners = work.partners }
        let isInterrupted = partners.contains { !state.isConnected($0) }
        if work.items == 0, !isInterrupted { partners = [] }
        report = job.update(lanes, items: work.items, networkRate: rates.download + rates.upload,
                            isConnected: state.connections.values.contains(where: \.connected), isInterrupted: isInterrupted, now: .now)
        if uploads.isGuessing { report.timeRemaining = nil }
        for (id, status) in state.folders where !status.state.isEmpty && status.state != "error" {
            memory.folderSizes[id] = SnapshotContext.Size(bytes: status.globalBytes, files: status.globalFiles)
        }
    }

    // MARK: Publishing

    func makeSnapshot(now: Date = .now) -> SyncSnapshot {
        var engine = EngineInfo()
        engine.phase = phase
        engine.management = management
        engine.version = installedVersion
        engine.webInterface = client?.endpoint.url
        engine.update = engineUpdate
        // Of a Syncthing at an address someone typed in, not even the place is known.
        if settings.ownEngine == nil { engine.home = home }
        engine.binary = program
        if management == .standalone { engine.logFile = host.log }
        var context = SnapshotContext(now: now, engine: engine)
        context.isMacOffline = conditions.isOffline
        context.settlesAt = settlesAt
        // Where everything had been paused by hand before, no rule and no clock will resume it.
        if let pause = memory.pause, !pause.devices.isEmpty { context.pause = pause.state }
        context.rates = rates
        context.deviceRates = deviceRates.mapValues { ($0.download, $0.upload) }
        context.uploadRemaining = uploadRemaining
        context.job = report
        context.rememberedSizes = memory.folderSizes
        context.trafficToday = memory.traffic.today(now)
        context.isSlowModeActive = settings.slowMode.isActive(at: now)
        context.heldLinks = heldLinks
        context.dismissedRequests = memory.dismissedRequests
        context.logins = Set(memory.sshTargets.keys)
        context.answerTime = answerTime
        var snapshot = state.makeSnapshot(context)
        snapshot.gitHandoffs = handoffStatuses(in: snapshot, now: now)
        snapshot.gitAutomation = gitAutomation
        for (id, settings) in memory.gitDiscovery {
            snapshot.gitAutomation[id, default: .init()].isEnabled = settings.enabled
            snapshot.gitAutomation[id]?.createsCheckouts = settings.enabled && settings.createsCheckouts == true
            snapshot.gitAutomation[id, default: .init()].excluded = settings.excluded.sorted()
        }
        snapshot.reusesPassword = commonPassword != nil
        snapshot.formerFolders = memory.formerFolders
        guard phase == .running else {
            snapshot.clearLiveState()
            snapshot.status = snapshot.resolvedStatus()
            return snapshot
        }
        return snapshot
    }

    func publish() {
        let now = Date.now
        var snapshot = makeSnapshot(now: now)
        // A pause, disconnect, error, overlapping download or freshness expiry invalidates the last
        // successful check even after reconnecting.
        for status in snapshot.gitHandoffs where status.phase == .waiting && (gitChecks[status.id]?.phase == .ready || gitChecks[status.id]?.phase == .review) {
            gitEpochs[status.id, default: 0] += 1
            gitChecks[status.id] = nil
        }
        // The first look at a new folder isn't one of the scans that happen all the time.
        let isRoutine = snapshot.folders.allSatisfy { $0.isPaused || $0.lastScan != nil }
        let (status, wait) = smoother.smooth(snapshot.status, isRoutine: isRoutine, now: now)
        snapshot.status = status
        if let wait {
            recheck?.cancel()
            recheck = Task { [weak self] in
                try? await Task.sleep(for: .seconds(wait + 0.05))
                if !Task.isCancelled { await self?.publish() }
            }
        }
        // The settings and the battery aren't part of a snapshot, so this can change on its own.
        sleepBlocker.set(settings.keepsMacAwake && snapshot.status == .syncing && !conditions.isOnBattery)
        guard snapshot != published else { return }
        published = snapshot
        for subscriber in subscribers.values { subscriber.yield(snapshot) }
    }

    public func setAttentive(_ isAttentive: Bool) {
        guard self.isAttentive != isAttentive else { return }
        self.isAttentive = isAttentive
        if isAttentive {
            samplerWait?.cancel()
            lookAgain()
        }
    }

    func settle(for seconds: TimeInterval) { settlesAt = max(settlesAt, .now + seconds) }

    // Don't begin using a new baseline until it has survived a synchronous save.
    func saveHandoffs(_ records: [GitHandoffRecord], discovery: [String: GitDiscoverySettings]? = nil) throws {
        var updated = memory
        updated.gitHandoffs = records
        if let discovery { updated.gitDiscovery = discovery }
        guard store.save(updated) else {
            throw ActionError("Couldn’t save Git Handoff settings. Keep the .git exclusions in place and check disk space.")
        }
        let changed = Set(memory.gitHandoffs.map(\.handoff.id)).symmetricDifference(records.map(\.handoff.id))
        if !changed.isEmpty {
            for record in memory.gitHandoffs + records where changed.contains(record.handoff.id) {
                invalidateParents(of: record.handoff)
            }
        }
        savedMemory = updated
        memory = updated
    }

    func saveMemory(force: Bool = false) {
        guard force || Date.now.timeIntervalSince(savedAt) > 30 else { return }
        savedAt = .now
        let pendingMemory = memory != savedMemory ? memory : nil
        let newest = state.newestActivityID
        let pendingActivity = newest != nil && newest != savedActivity ? state.activity : nil
        if force {
            if let pendingMemory, store.save(pendingMemory) { savedMemory = pendingMemory }
            if let pendingActivity, let newest {
                store.save(pendingActivity)
                savedActivity = newest
            }
            if pendingMemory == nil, pendingActivity == nil { store.flush() }
        } else {
            guard store.file != nil, pendingMemory != nil || pendingActivity != nil else { return }
            if let pendingMemory { savedMemory = pendingMemory }
            if let newest, pendingActivity != nil { savedActivity = newest }
            store.saveInBackground(memory: pendingMemory, activity: pendingActivity) { [weak self] in
                guard let pendingMemory else { return }
                Task { await self?.noteMemorySaveFailed(pendingMemory) }
            }
        }
    }

    private func noteMemorySaveFailed(_ attempted: SessionMemory) {
        if savedMemory == attempted { savedMemory = nil }
    }

    private func noteDiskChange(_ event: SyncthingEvent, isReplay: Bool = false) {
        let change: SyncthingEvent.DiskChange
        switch event.payload {
        case .localChange(let value), .remoteChange(let value): change = value
        default: return
        }
        let includes = gitIncludeFiles[change.folder] ?? []
        let includeChanged = includes.contains { GitPathScope.overlaps($0, with: change.path) }
        let now = Date.now
        for record in memory.gitHandoffs where record.handoff.folderID == change.folder {
            let handoff = record.handoff
            if includeChanged || GitPathScope.overlaps(handoff.path, with: change.path) {
                gitEpochs[handoff.id, default: 0] += 1
                gitChecks[handoff.id] = nil
                gitRetryAfter[handoff.id] = nil
                // Shorten long failure backoff on live edits so resolved issues recover promptly
                // without letting rapid writes inside a blocked repo defeat retry throttling.
                if !isReplay, let failure = gitFailures[handoff.id], failure.retry > now + 15 {
                    gitFailures[handoff.id] = (failure.count, now + 15)
                }
            }
        }
        guard ConflictedFile.parse(change.path) != nil else { return }
        conflictScans[change.folder] = nil
        if change.action == "deleted" { memory.knownConflicts[change.folder]?.remove(change.path) }
        else { memory.knownConflicts[change.folder, default: []].insert(change.path) }
    }

    // MARK: Policies

    public func apply(_ settings: AppSettings) async {
        let old = self.settings
        self.settings = settings
        if old.ownEngine != settings.ownEngine {
            generation += 1
            state = DaemonState()
            standstills.reset()
            resetStuckProbes()
            conflictScans = [:]
            client = nil
            engineUpdate = .unknown
            phase = .checking
            // When the app has just started, it's the one from last time.
            if !loops.isEmpty { memory.traffic.expectAnotherRun() }
            eventWait?.cancel()
            lookAgain()
        }
        if old.normalLimits != settings.normalLimits, let limits = settings.normalLimits {
            if memory.limitsBeforeSlowMode != nil { memory.limitsBeforeSlowMode = limits }
            else { try? await setLimits(limits) }
        }
        await applyPolicies()
        publish()
    }

    private func runPolicies() async {
        while !Task.isCancelled {
            await applyPolicies()
            publish()
            let untilResume = memory.pause?.until?.timeIntervalSinceNow ?? .infinity
            try? await Task.sleep(for: .seconds(min(15, max(0.5, untilResume))))
        }
    }

    private func resetGitAfterNetworkChange() {
        let now = Date.now
        gitRetryAfter.removeAll()
        for (id, failure) in gitFailures where failure.retry > now + 5 {
            gitFailures[id] = (failure.count, now + 5)
        }
        wakeGitHandoffs()
    }

    func handle(_ event: SystemMonitor.Event) async {
        switch event {
        case .conditions(let new):
            conditions = new
            await applyPolicies()
        case .networkChanged:
            settle(for: 15)
            await GitHandoffTransport.closeConnections()
            await provisioner.closeConnections()
            resetGitAfterNetworkChange()
        case .woke(let slept):
            settle(for: 30)
            lookAgain()
            samplerWait?.cancel()
            if slept > 15 {
                await GitHandoffTransport.closeConnections()
                await provisioner.closeConnections()
            }
            // After a long sleep the old connections are dead, but Syncthing only notices when a ping goes
            // unanswered, up to five minutes later. Reconnecting right away saves that wait.
            if slept > 180, phase == .running {
                try? await Task.sleep(for: .seconds(4))
                for peer in state.peers where !peer.paused { try? await reconnect(peer.deviceID) }
                resetGitAfterNetworkChange()
            } else if slept > 15 {
                try? await Task.sleep(for: .seconds(2))
                resetGitAfterNetworkChange()
            }
        }
        publish()
    }

    func applyPolicies() async {
        // One round at a time. A second one would act on what the first is about to change.
        if isApplyingPolicies { return owesPolicies = true }
        isApplyingPolicies = true
        defer { isApplyingPolicies = false }
        repeat {
            owesPolicies = false
            guard phase == .running, client != nil, state.configuration != nil, pauseChanges == 0, !isQuitting else { return }
            trimPauseRecord()
            switch policy.decide(settings: settings, conditions: conditions, record: memory.pause, now: .now) {
            case .nothing:
                if isPauseIncomplete, let pause = memory.pause, pause.isAutomatic { try? await pauseServers(pause.reason, until: nil) }
            case .pause(let reason): try? await pauseServers(reason, until: nil)
            case .resume: try? await resumeServers()
            }
            await applySlowMode()
        } while owesPolicies
    }

    /// The daemon goes on without the app, so nothing may be paused or slowed down on the way out anymore.
    func stopPolicies() async {
        isQuitting = true
        while isApplyingPolicies, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// Changes that take several requests go one after the other. A second one at the same time would start from what the
    /// first is about to change, and undo half of it.
    func inTurn<T>(_ change: () async throws -> T) async rethrows -> T {
        if isChanging { await withCheckedContinuation { waitingChanges.append($0) } }
        isChanging = true
        defer { if waitingChanges.isEmpty { isChanging = false } else { waitingChanges.removeFirst().resume() } }
        return try await change()
    }

    /// Someone resumed servers one by one, here or in the web interface. The others still have to be resumed when the
    /// pause is over.
    private func trimPauseRecord() {
        guard let record = memory.pause else { return }
        let known = state.peers.filter { record.devices.contains($0.deviceID) }, left = known.filter(\.paused).map(\.deviceID)
        guard left.count < record.devices.count else { return }
        if left.isEmpty {
            memory.pause = nil
            if record.isAutomatic, !known.isEmpty, !isPauseIncomplete { policy.userResumed(from: record, settings: settings, conditions: conditions) }
        } else {
            memory.pause?.devices = left
        }
        saveMemory(force: true)
    }

    func noteUserResumed() { policy.userResumed(from: memory.pause, settings: settings, conditions: conditions) }

    private func applySlowMode() async {
        guard let current = state.configuration.map({ EngineOptions($0.options).limits }) else { return }
        if settings.slowMode.isActive(at: .now) {
            if memory.limitsBeforeSlowMode == nil {
                memory.limitsBeforeSlowMode = current
                saveMemory(force: true)
            }
            var slow = settings.slowMode.limits
            // Slow mode has no opinion about that, and switching it off would make things faster.
            slow.includeLocalNetwork = (memory.limitsBeforeSlowMode ?? current).includeLocalNetwork
            if current != slow { try? await setLimits(slow) }
        } else if let normal = memory.limitsBeforeSlowMode {
            if current != normal {
                do { try await setLimits(normal) } catch { return } // Tried again on the next round.
            }
            memory.limitsBeforeSlowMode = nil
            saveMemory(force: true)
        }
    }

    func setLimits(_ limits: SpeedLimits) async throws {
        guard let client, phase == .running else { throw SyncthingError.notRunning }
        try await client.patchOptions(["maxRecvKbps": .int(Int64(limits.download)), "maxSendKbps": .int(Int64(limits.upload)), "limitBandwidthInLan": .bool(limits.includeLocalNetwork)])
        try await fetch([.configuration], client)
    }
}

extension SyncSnapshot {
    /// Without a running daemon there are no connections and nothing is known to be in sync.
    fileprivate mutating func clearLiveState() {
        for index in servers.indices where !servers[index].isPaused { servers[index].link = .offline(.unknown) }
        for index in folders.indices where !folders[index].isPaused { folders[index].state = .unknown }
        transfer = TransferSummary()
        problems = []
        requests = []
    }
}
