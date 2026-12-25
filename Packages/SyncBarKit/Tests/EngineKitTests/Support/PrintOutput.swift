/// `launchctl print` as recorded on macOS 27.2 with the real Syncthing v2.2.0 (names and paths replaced).
enum PrintOutput {
    static let running = job(state: "running", details: """
    \truns = 1
    \tpid = 31681
    \timmediate reason = speculative
    \tforks = 1
    \texecs = 1
    \tinitialized = 1
    \ttrampolined = 1
    \tstarted suspended = 0
    \tproxy started suspended = 0
    \tchecked allocations = 0 (queried = 1)
    \tchecked allocations reason = no host
    \tchecked allocations flags = 0x0
    \tlast exit code = (never exited)
    """)
    /// Between two attempts while another program has the port.
    static let crashLooping = job(state: "spawn scheduled", details: "\truns = 4\n\tlast exit code = 1")
    /// `kill -9`, less than ten seconds after the start.
    static let killed = job(state: "spawn scheduled", details: "\truns = 1\n\tlast terminating signal = Killed: 9")
    /// Shut down from the web interface.
    static let idle = job(state: "not running", details: "\truns = 9\n\tlast exit code = 0")
    /// Restarted twice in a row from the web interface; the second start has to wait.
    static let restartPending = job(state: "spawn scheduled", details: "\truns = 8\n\tlast exit code = 3")
    static let shuttingDown = job(state: "SIGTERMed", details: "\truns = 11\n\tpid = 45152\n\tlast exit code = 0")
    /// The binary has been deleted. launchd watches for its return, hence the event trigger.
    static let missingBinary = job(state: "spawn scheduled", details: """
    \truns = 1
    \tlast exit code = 78: EX_CONFIG

    \tevent triggers = {
    \t\tcom.example.syncbar.syncthing => {
    \t\t\tkeepalive = 0
    \t\t\tservice = com.example.syncbar.syncthing
    \t\t\tstream = com.apple.launchd.helper
    \t\t\tmonitor = com.apple.UserEventAgent-Aqua
    \t\t\tdescriptor = {
    \t\t\t\t"Executable" => "/Users/sam/Library/Application Support/SyncBar/Engine/syncthing"
    \t\t\t\t"SkipImmediatePoll" => false
    \t\t\t}
    \t\t}
    \t}
    """)

    static let unknownJob = """
    Bad request.
    Could not find service "com.example.syncbar.syncthing" in domain for user gui: 501
    """

    static func job(state: String, details: String) -> String {
        """
        gui/501/com.example.syncbar.syncthing = {
        \tactive count = \(state == "running" ? 1 : 0)
        \tpath = /Users/sam/Library/LaunchAgents/com.example.syncbar.syncthing.plist
        \ttype = LaunchAgent
        \tstate = \(state)

        \tprogram = /Users/sam/Library/Application Support/SyncBar/Engine/syncthing
        \targuments = {
        \t\t/Users/sam/Library/Application Support/SyncBar/Engine/syncthing
        \t\tserve
        \t\t--no-browser
        \t\t--home=/Users/sam/Library/Application Support/Syncthing
        \t}

        \tworking directory = /Users/sam

        \tstdout path = /Users/sam/Library/Logs/SyncBar/syncthing.log
        \tstderr path = /Users/sam/Library/Logs/SyncBar/syncthing.log
        \tinherited environment = {
        \t\tSSH_AUTH_SOCK => /var/run/com.apple.launchd.9es5HrWAYg/Listeners
        \t}

        \tdefault environment = {
        \t\tPATH => /usr/bin:/bin:/usr/sbin:/sbin
        \t}

        \tenvironment = {
        \t\tOSLogRateLimit => 64
        \t\tSTNORESTART => 1
        \t\tHOME => /Users/sam
        \t\tXPC_SERVICE_NAME => com.example.syncbar.syncthing
        \t}

        \tdomain = gui/501 [100015]
        \tasid = 100015
        \tminimum runtime = 10
        \texit timeout = 60
        \(details)

        \tsemaphores = {
        \t\tsuccessful exit => 0
        \t}

        \tresource coalition = {
        \t\tID = 157596
        \t\ttype = resource
        \t\tstate = active
        \t\tactive count = 1
        \t\tname = com.example.syncbar.syncthing
        \t}

        \tjetsam coalition = {
        \t\tID = 157597
        \t\ttype = jetsam
        \t\tstate = active
        \t\tactive count = 1
        \t\tname = com.example.syncbar.syncthing
        \t}

        \tspawn type = daemon (3)
        \tjetsam priority = 40
        \tjetsam memory limit (active) = (unlimited)
        \tjetsam memory limit (inactive) = (unlimited)
        \tjetsamproperties category = daemon
        \tjetsam thread limit = 32
        \tcpumon = default
        \tsanitizer flags = 0x0

        \tproperties = runatload | inferred program
        }

        """
    }
}
