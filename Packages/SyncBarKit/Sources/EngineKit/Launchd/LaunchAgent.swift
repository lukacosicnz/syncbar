import Foundation

/// A per-user launchd job. launchd keeps the daemon running; this only tells it what to do, so nothing here
/// has to stay alive for syncing to continue.
///
/// Every operation can be repeated safely and finishes even when its task is canceled. launchd works on its
/// own schedule: a command that has returned may have achieved nothing yet, or never will. So each step is
/// checked against what launchd says about the job afterwards.
public struct LaunchAgent: Sendable {
    public let label: String
    public let plist: URL
    /// The file launchd writes the daemon's output to, if it is ours to look after.
    let log: EngineLog?
    let launchd: Launchd

    public init(label: String, plist: URL) { self.init(label: label, plist: plist, log: nil) }

    init(label: String, plist: URL, log: EngineLog?, launchd: Launchd = Launchd()) {
        self.label = label
        self.plist = plist
        self.log = log
        self.launchd = launchd
    }

    private var domain: String { "gui/\(getuid())" }
    private var job: String { "\(domain)/\(label)" }

    // MARK: Status

    /// What launchd makes of the agent right now. Takes a few milliseconds.
    ///
    /// A start that goes wrong is `.failing` from the first time on. Waiting for the second would only keep the
    /// news back for ten seconds. A daemon that crashes after running well rarely gets there, because launchd
    /// has started it again before anyone looks.
    public func status() async -> LaunchAgentStatus {
        let service = await describe()
        if let service, let pid = service.pid { return status(of: service, runningAs: pid) }
        guard SafeFile.exists(plist) else { return .notInstalled }
        if launchd.isBlocked(plist) { return .blocked }
        guard let service else { return .notLoaded }
        // After a requested restart (exit code 3 or 4) launchd may take up to ten seconds. That is a pause, not a failure.
        guard service.lastExit.isFailure else { return .idle }
        CrashLoops.note(label)
        return .failing(exitCode: service.lastExit.code)
    }

    /// In a crash loop the process does run, for a fraction of a second out of every ten. If it was seen failing
    /// just before, being alive counts for nothing until it has lasted longer than such an attempt.
    private func status(of service: ServiceDescription, runningAs pid: pid_t) -> LaunchAgentStatus {
        if service.lastExit.isFailure, CrashLoops.contains(label), let age = launchd.age(pid), age < CrashLoops.longestAttempt {
            return .failing(exitCode: service.lastExit.code)
        }
        CrashLoops.forget(label)
        return .running(pid: pid)
    }

    // MARK: Control

    /// Starts the daemon, now and at every login. Does nothing if it is already running.
    ///
    /// Returns once launchd has started the process. Whether Syncthing gets past its own checks shows in
    /// `status()` a moment later.
    public func start() async throws(EngineError) {
        try await allowRunning()
        if await describe()?.isRunning == true { return }
        try await load()
    }

    /// Stops the daemon and keeps it from coming back at the next login. Returns when the process is gone,
    /// which takes Syncthing a second or so, and up to a minute with a very large database.
    public func stop() async throws(EngineError) {
        if !SafeFile.exists(plist), !(await isLoaded) { return }
        _ = await launchd.launchctl("disable", job)
        try await unload()
    }

    /// Stops and starts the daemon, or just starts it when it wasn't running.
    public func restart() async throws(EngineError) {
        try await allowRunning()
        if let service = await describe(), service.isRunning, let pid = service.pid, canRestartInPlace(service, pid) {
            // One request, after which launchd needs nothing more from us: the daemon comes back even if the
            // app quits this very moment. It waits for the old process, hence the patience.
            let result = await launchd.launchctl("kickstart", "-k", job, timeout: 90)
            if result.succeeded, await hasStarted() { return }
        }
        try await load()
    }

    /// Starts the daemon if it is off although nobody stopped it, and returns whether that was necessary.
    ///
    /// Updating, repairing and some restarts take it out of launchd for a moment. If the app ends right then,
    /// nobody puts it back before the next login. So this is worth calling whenever the app launches.
    @discardableResult
    public func resumeIfInterrupted() async throws(EngineError) -> Bool {
        guard await status() == .notLoaded, !(await isStoppedForGood()) else { return false }
        try await start()
        return true
    }

    /// Whether `stop()` was the last word. When in doubt it was: better to have the user press Start than to
    /// start what they have stopped.
    private func isStoppedForGood() async -> Bool {
        let result = await launchd.launchctl("print-disabled", domain)
        guard result.succeeded else { return true }
        // "com.example.syncthing" => disabled
        return result.text.split(whereSeparator: \.isNewline).contains { $0.contains("\"\(label)\"") && !$0.contains("=> enabled") }
    }

    /// Restarting in place keeps the definition launchd has in memory, and makes a daemon that has only
    /// just started sit out the rest of its ten seconds.
    private func canRestartInPlace(_ service: ServiceDescription, _ pid: pid_t) -> Bool {
        // The age of the process only tells when the definition was loaded if there was none before it.
        guard service.runs == 1 else { return false }
        guard let age = launchd.age(pid), age > Launchd.throttleInterval, log?.isTooBig != true else { return false }
        guard let changed = try? FileManager.default.attributesOfItem(atPath: plist.path)[.modificationDate] as? Date else { return false }
        return changed < Date.now.addingTimeInterval(-age)
    }

    /// Clears the way for a start: the plist is there, the user hasn't objected, and an earlier `stop()` is undone.
    private func allowRunning() async throws(EngineError) {
        guard SafeFile.exists(plist) else { throw .launchFailed("Its launch agent “\(plist.lastPathComponent)” is missing.") }
        // launchd would accept this and then fail every ten seconds, without a word in any log.
        if let program = AgentFile(plist)?.program, program.hasPrefix("/"), !FileManager.default.isExecutableFile(atPath: program) {
            throw .launchFailed("The program “\((program as NSString).abbreviatingWithTildeInPath)” is missing.")
        }
        if launchd.isBlocked(plist) { throw .blockedInSystemSettings }
        await undoStop()
    }

    /// Lets the job be loaded again after `stop()`. launchd remembers that by name, even for a deleted plist.
    func undoStop() async { _ = await launchd.launchctl("enable", job) }

    /// Hands launchd the plist as it is now, and makes sure it has acted on it.
    ///
    /// A job that is loaded but not running is unloaded first, rather than kicked: `kickstart` waits until the
    /// ten seconds since the last attempt are over, and `kickstart -k` waits twice.
    private func load() async throws(EngineError) {
        var complaint = ""
        for _ in 0..<5 {
            try await unload()
            log?.prepareForStart()
            let result = await launchd.launchctl("bootstrap", domain, plist.path)
            if await hasStarted() { return }
            if launchd.isBlocked(plist) { throw .blockedInSystemSettings }
            // "5: Input/output error" can mean that the old job isn't quite gone, among many other things.
            complaint = result.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            await launchd.pause(0.5)
        }
        throw .launchFailed(explanation(for: complaint))
    }

    /// Waits for a freshly loaded job to be started. `false` when launchd has dropped it again.
    private func hasStarted() async -> Bool {
        for attempt in 0..<20 {
            guard let service = await describe() else { return false }
            if service.isRunning || service.lastExit != .none { return true }
            // An agent that doesn't start by itself when loaded.
            if attempt == 5 { _ = await launchd.launchctl("kickstart", job) }
            await launchd.pause(0.1)
        }
        return false
    }

    /// Whether launchd is looking after the job: running, waiting for the next attempt, or idle.
    var isLoaded: Bool { get async { await describe() != nil } }

    /// Takes the job out of launchd and waits until it is really gone. `bootout` returns long before that,
    /// and loading the job again in the meantime fails. The next login still brings the daemon back.
    func unload() async throws(EngineError) {
        for attempt in 0..<600 { // A good minute: after 60 seconds launchd kills the process.
            guard let service = await describe() else { return CrashLoops.forget(label) }
            if attempt % 20 == 0, !service.isShuttingDown { _ = await launchd.launchctl("bootout", job) }
            await launchd.pause(0.1)
        }
        throw .didNotStop
    }

    /// `nil` when launchd doesn't have the job. Any other trouble counts as "still there", so that nobody
    /// takes a failed question for proof that the daemon has stopped.
    private func describe() async -> ServiceDescription? {
        let result = await launchd.launchctl("print", job, timeout: 10)
        return result.status == Launchd.unknownJob ? nil : ServiceDescription(result.succeeded ? result.text : "")
    }

    /// launchctl answers "5: Input/output error" to nearly everything, so look for the usual suspects here.
    private func explanation(for complaint: String) -> String {
        if SafeFile.isQuarantined(plist) { return "Its launch agent is marked as downloaded from the internet, which macOS doesn’t accept." }
        if AgentFile(plist)?.label != label { return "Its launch agent “\(plist.lastPathComponent)” is damaged." }
        return complaint.isEmpty ? "launchd dropped it without giving a reason." : "launchd says: \(complaint)."
    }
}
