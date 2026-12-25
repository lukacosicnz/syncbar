import Foundation

/// The launch agent this version of the app wants for its own Syncthing.
struct AgentPlist: Encodable {
    var label: String
    var programArguments: [String]
    var environmentVariables: [String: String]
    var workingDirectory: String
    var standardOutPath: String
    var standardErrorPath: String
    var runAtLoad = true
    /// Exit code 0 means someone asked Syncthing to quit. Anything else brings it back: a crash, a requested
    /// restart (3) or an update it has installed by itself (4).
    var keepAlive = ["SuccessfulExit": false]
    var throttleInterval = Int(Launchd.throttleInterval)
    /// launchd would kill the process after five seconds. Closing a large database takes longer than that,
    /// and being cut short means checking it at the next start.
    var exitTimeOut = 60
    /// Not `Background`: that throttles disk and network, and syncing is the whole job.
    var processType = "Standard"

    enum CodingKeys: String, CodingKey {
        case label = "Label", programArguments = "ProgramArguments", environmentVariables = "EnvironmentVariables"
        case workingDirectory = "WorkingDirectory", standardOutPath = "StandardOutPath", standardErrorPath = "StandardErrorPath"
        case runAtLoad = "RunAtLoad", keepAlive = "KeepAlive", throttleInterval = "ThrottleInterval"
        case exitTimeOut = "ExitTimeOut", processType = "ProcessType"
    }

    init(_ paths: EnginePaths) {
        let user = FileManager.default.homeDirectoryForCurrentUser.path
        label = paths.label
        programArguments = [paths.binary.path, "serve", "--no-browser", "--home=\(paths.home.path)"]
        // Without STNORESTART Syncthing would restart itself inside its own supervisor and launchd would
        // never learn about a crash.
        environmentVariables = ["STNORESTART": "1", "HOME": user]
        workingDirectory = user
        standardOutPath = paths.log.path
        standardErrorPath = paths.log.path
    }

    /// Writes the plist unless the one on disk already says the same. Returns whether anything changed.
    func write(to url: URL) throws(EngineError) -> Bool {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let data: Data
        do { data = try encoder.encode(self) } catch { throw .configurationFailed("The launch agent couldn’t be created.") }

        let permissions = try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        if Self.contents(try? Data(contentsOf: url)) == Self.contents(data), permissions == 0o644, !SafeFile.isQuarantined(url) { return false }
        try SafeFile.createFolder(url.deletingLastPathComponent())
        try SafeFile.write(data, to: url, mode: 0o644)
        SafeFile.clearQuarantine(url)
        return true
    }

    private static func contents(_ data: Data?) -> NSDictionary? {
        data.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? NSDictionary }
    }
}

/// The parts of any launch agent's plist that say what it runs.
struct AgentFile: Sendable, Equatable {
    var url: URL
    var label: String
    var program: String
    var arguments: [String]
    var environment: [String: String]

    init?(_ url: URL) {
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let label = plist["Label"] as? String else { return nil }
        let arguments = plist["ProgramArguments"] as? [String] ?? []
        guard let program = plist["Program"] as? String ?? arguments.first else { return nil }
        self.url = url
        self.label = label
        self.program = program
        self.arguments = Array(arguments.dropFirst())
        environment = plist["EnvironmentVariables"] as? [String: String] ?? [:]
    }

    static func all(in folder: URL) -> [AgentFile] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "plist" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap(AgentFile.init)
    }
}
