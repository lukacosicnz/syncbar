import Foundation

/// Where a daemon's REST API lives and how to authenticate against it.
public struct SyncthingEndpoint: Hashable, Sendable {
    public var url: URL
    public var apiKey: String

    public init(url: URL, apiKey: String) {
        self.url = url
        self.apiKey = apiKey
    }

    public var port: Int { url.port ?? (url.scheme == "https" ? 443 : 80) }
    public var isLoopback: Bool { Self.isLoopback(host: url.host(percentEncoded: false) ?? "") }

    /// The beginning isn't enough: “127.example.com” can be anybody's server.
    static func isLoopback(host: String) -> Bool {
        var address = in_addr()
        if inet_pton(AF_INET, host, &address) == 1 { return UInt32(bigEndian: address.s_addr) >> 24 == 127 }
        return ["localhost", "::1", "[::1]"].contains(host.lowercased())
    }
}

public enum SyncthingError: Error, Sendable, Equatable {
    /// Nothing accepts connections at the address.
    case notRunning
    case timedOut
    /// The API key was refused, usually because it was regenerated in the web interface.
    case unauthorized
    /// Syncthing refuses the `Host` header (a non-local address without the host check disabled).
    case hostCheckFailed
    /// Something answered, but it isn't Syncthing.
    case notSyncthing
    /// First start after a major update: every request is answered with a plain-text notice until the
    /// database has been converted, which can take a long time for big folders.
    case migratingDatabase
    case rejected(status: Int, message: String)
    case undecodable(String)
    case transport(String)
}

extension SyncthingError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notRunning: "Syncthing isn’t running."
        case .timedOut: "Syncthing didn’t answer in time."
        case .unauthorized: "Syncthing refused the API key."
        case .hostCheckFailed: "Syncthing refused the connection because of its host check."
        case .notSyncthing: "Another program is answering at Syncthing’s address."
        case .migratingDatabase: "Syncthing is updating its database. This can take a while."
        case .rejected(_, let message): message.isEmpty ? "Syncthing refused the request." : message.prefix(1).uppercased() + message.dropFirst()
        case .undecodable: "Syncthing sent an answer this app doesn’t understand."
        case .transport(let message): message
        }
    }
}

/// Thin, stateless wrapper around the Syncthing REST API.
public struct SyncthingClient: Sendable {
    public let endpoint: SyncthingEndpoint

    public init(endpoint: SyncthingEndpoint) { self.endpoint = endpoint }

    // MARK: Identity

    public struct Identity: Sendable, Equatable {
        public var deviceID: DeviceID
        public var version: String
    }

    /// Who is listening at the address? It could be any program, so this doesn't show it the API key.
    ///
    /// Syncthing names itself in the headers of its answers, but not when it refuses a request and has a password for
    /// its web interface. This is the one address that is open to everybody.
    public func identify(timeout: TimeInterval = 3) async throws(SyncthingError) -> Identity {
        let (data, response) = try await send("GET", "/rest/noauth/health", showsKey: false, timeout: timeout)
        if Self.isMigrationNotice(data) { throw .migratingDatabase }
        guard let id = response.value(forHTTPHeaderField: "X-Syncthing-Id"), !id.isEmpty else { throw .notSyncthing }
        return Identity(deviceID: DeviceID(trusted: id), version: response.value(forHTTPHeaderField: "X-Syncthing-Version") ?? "")
    }

    // MARK: Reading

    public func status() async throws(SyncthingError) -> SystemStatus { try await get("/rest/system/status") }
    public func version() async throws(SyncthingError) -> SystemVersion { try await get("/rest/system/version") }
    public func connections() async throws(SyncthingError) -> Connections { try await get("/rest/system/connections") }
    public func configuration() async throws(SyncthingError) -> Configuration { try await get("/rest/config") }
    /// Where the devices it has looked for, or heard of on the local network, can be reached.
    public func discovery() async throws(SyncthingError) -> [String: DiscoveredDevice] { try await get("/rest/system/discovery") }
    public func deviceStatistics() async throws(SyncthingError) -> [String: DeviceStatistics] { try await get("/rest/stats/device") }
    public func folderStatistics() async throws(SyncthingError) -> [String: FolderStatistics] { try await get("/rest/stats/folder") }

    public func folderStatus(_ folder: String) async throws(SyncthingError) -> FolderStatus {
        try await get("/rest/db/status", ["folder": folder], timeout: 60)
    }
    public func completion(folder: String, device: DeviceID) async throws(SyncthingError) -> Completion {
        try await get("/rest/db/completion", ["folder": folder, "device": device.rawValue], timeout: 60)
    }
    public func folderErrors(_ folder: String, limit: Int = 200) async throws(SyncthingError) -> [FileError] {
        (try await get("/rest/folder/errors", ["folder": folder, "page": "1", "perpage": "\(limit)"]) as FolderErrors).errors
    }
    public func need(_ folder: String, limit: Int = 200) async throws(SyncthingError) -> FolderNeed {
        try await get("/rest/db/need", ["folder": folder, "page": "1", "perpage": "\(limit)"], timeout: 60)
    }
    public func remoteNeed(folder: String, device: DeviceID, limit: Int = 200) async throws(SyncthingError) -> [NeededFile] {
        (try await get("/rest/db/remoteneed", ["folder": folder, "device": device.rawValue, "page": "1", "perpage": "\(limit)"], timeout: 60) as RemoteNeed).files
    }
    /// Short ID of the device that changed a file last.
    public func lastModifier(folder: String, path: String) async throws(SyncthingError) -> String? {
        struct Answer: Decodable { struct Version: Decodable { var modifiedBy: String? }; var global: Version? }
        return (try await get("/rest/db/file", ["folder": folder, "file": path]) as Answer).global?.modifiedBy
    }

    /// Check on each device. A directory visible in the global tree can still be ignored locally.
    /// The share root itself is outside the index and is validated by the caller.
    public func isIndexedDirectory(folder: String, path: String) async throws(SyncthingError) -> Bool {
        if path.isEmpty { return true }
        struct Entry: Decodable {
            let name, type: String
            let deleted, ignored, invalid, mustRescan: Bool

            func matches(_ path: String) -> Bool {
                name == path && type == "FILE_INFO_TYPE_DIRECTORY" && !deleted && !ignored && !invalid && !mustRescan
            }
        }
        struct Answer: Decodable { let local, global: Entry? }
        do {
            let result: Answer = try await get("/rest/db/file", ["folder": folder, "file": path])
            return result.local?.matches(path) == true && result.global?.matches(path) == true
        } catch .rejected(status: 404, message: _) {
            return false
        }
    }

    public func pendingDevices() async throws(SyncthingError) -> [String: PendingDevice] { try await get("/rest/cluster/pending/devices") }
    public func pendingFolders() async throws(SyncthingError) -> [String: PendingFolder] { try await get("/rest/cluster/pending/folders") }
    public func upgradeInfo() async throws(SyncthingError) -> UpgradeInfo { try await get("/rest/system/upgrade", timeout: 40) }
    public func restartRequired() async throws(SyncthingError) -> Bool {
        (try await get("/rest/config/restart-required") as [String: Bool])["requiresRestart"] ?? false
    }
    public func log() async throws(SyncthingError) -> [LogEntry] {
        (try await get("/rest/system/log") as [String: [LogEntry]?])["messages"].flatMap { $0 } ?? []
    }

    /// Long-polls for events after `since`. Returns an empty array when `timeout` passes quietly.
    public func events(since: Int, timeout: Int, types: [String] = SyncthingEvent.subscribedTypes) async throws(SyncthingError) -> [SyncthingEvent] {
        try await get("/rest/events", ["since": "\(since)", "timeout": "\(timeout)", "events": types.joined(separator: ",")],
                      timeout: TimeInterval(timeout) + 15)
    }

    /// Every item in a folder's index, as a tree. Big: only for things the user explicitly asks for.
    public func tree(_ folder: String) async throws(SyncthingError) -> [TreeEntry] { try decode(try await treeData(folder)) }

    /// Raw JSON of `/rest/db/browse`, so callers that only need a few paths can scan it without decoding the whole tree.
    public func treeData(_ folder: String, prefix: String = "") async throws(SyncthingError) -> Data {
        var query = ["folder": folder]
        if !prefix.isEmpty { query["prefix"] = prefix }
        return try await checked("GET", "/rest/db/browse", query, timeout: 120)
    }

    public func ignores(_ folder: String) async throws(SyncthingError) -> IgnoreList { try await get("/rest/db/ignores", ["folder": folder]) }

    // MARK: Actions

    /// `device == nil` means every device, including the daemon's own entry.
    public func pause(_ device: DeviceID? = nil) async throws(SyncthingError) { try await post("/rest/system/pause", device.map { ["device": $0.rawValue] } ?? [:]) }
    public func resume(_ device: DeviceID? = nil) async throws(SyncthingError) { try await post("/rest/system/resume", device.map { ["device": $0.rawValue] } ?? [:]) }
    public func scan(_ folder: String?) async throws(SyncthingError) { try await post("/rest/db/scan", folder.map { ["folder": $0] } ?? [:], timeout: 600) }
    /// Looks only at these items.
    public func scan(_ folder: String, paths: [String]) async throws(SyncthingError) {
        for start in stride(from: 0, to: paths.count, by: 100) {
            _ = try await checked("POST", "/rest/db/scan", ["folder": folder], subpaths: Array(paths[start..<min(start + 100, paths.count)]), timeout: 600)
        }
    }
    public func overrideRemoteChanges(_ folder: String) async throws(SyncthingError) { try await post("/rest/db/override", ["folder": folder]) }
    public func revertLocalChanges(_ folder: String) async throws(SyncthingError) { try await post("/rest/db/revert", ["folder": folder]) }
    public func shutdown() async throws(SyncthingError) { try await post("/rest/system/shutdown") }
    public func restart() async throws(SyncthingError) { try await post("/rest/system/restart") }
    /// Downloads, verifies and installs the latest release, then restarts the daemon.
    /// - Returns: whether there was a newer one. If not, Syncthing says nothing and goes on.
    public func performUpgrade() async throws(SyncthingError) -> Bool { try await !checked("POST", "/rest/system/upgrade", timeout: 300).isEmpty }

    public func dismissPendingDevice(_ device: DeviceID) async throws(SyncthingError) {
        _ = try await checked("DELETE", "/rest/cluster/pending/devices", ["device": device.rawValue])
    }
    public func dismissPendingFolder(_ folder: String, from device: DeviceID) async throws(SyncthingError) {
        _ = try await checked("DELETE", "/rest/cluster/pending/folders", ["folder": folder, "device": device.rawValue])
    }

    /// Saves ignore patterns. Syncthing stores even an invalid list and then stops the folder, so a
    /// rejected list is rolled back before the error is reported.
    public func setIgnores(_ folder: String, _ patterns: [String], replacing expected: IgnoreList? = nil) async throws(SyncthingError) {
        let list = try await ignores(folder)
        if let expected, expected != list {
            throw .rejected(status: 409, message: "The ignore patterns changed. Review them before trying again.")
        }
        let previous = list.ignore
        let body: JSONValue = ["ignore": .array(patterns.map(JSONValue.string))]
        let result: IgnoreList = try decode(try await checked("POST", "/rest/db/ignores", ["folder": folder], body: body, timeout: 60))
        guard let message = result.error, !message.isEmpty else { return }
        _ = try? await checked("POST", "/rest/db/ignores", ["folder": folder], body: ["ignore": .array(previous.map(JSONValue.string))], timeout: 60)
        throw .rejected(status: 200, message: message)
    }

    // MARK: Configuration writes

    public func folderDefaults() async throws(SyncthingError) -> JSONValue { try await get("/rest/config/defaults/folder") }
    public func deviceDefaults() async throws(SyncthingError) -> JSONValue { try await get("/rest/config/defaults/device") }
    public func putFolder(_ id: String, _ value: JSONValue) async throws(SyncthingError) { _ = try await checked("PUT", path(ofFolder: id), body: value) }
    public func patchFolder(_ id: String, _ value: JSONValue) async throws(SyncthingError) { _ = try await checked("PATCH", path(ofFolder: id), body: value) }
    public func deleteFolder(_ id: String) async throws(SyncthingError) { _ = try await checked("DELETE", path(ofFolder: id)) }
    public func putDevice(_ id: DeviceID, _ value: JSONValue) async throws(SyncthingError) { _ = try await checked("PUT", "/rest/config/devices/" + id.rawValue, body: value) }
    public func patchDevice(_ id: DeviceID, _ value: JSONValue) async throws(SyncthingError) { _ = try await checked("PATCH", "/rest/config/devices/" + id.rawValue, body: value) }
    public func deleteDevice(_ id: DeviceID) async throws(SyncthingError) { _ = try await checked("DELETE", "/rest/config/devices/" + id.rawValue) }
    public func patchOptions(_ value: JSONValue) async throws(SyncthingError) { _ = try await checked("PATCH", "/rest/config/options", body: value) }

    // MARK: Transport

    private func get<T: Decodable>(_ path: String, _ query: [String: String] = [:], timeout: TimeInterval = 15) async throws(SyncthingError) -> T {
        try decode(try await checked("GET", path, query, timeout: timeout))
    }

    private func post(_ path: String, _ query: [String: String] = [:], timeout: TimeInterval = 30) async throws(SyncthingError) {
        _ = try await checked("POST", path, query, timeout: timeout)
    }

    private func decode<T: Decodable>(_ data: Data) throws(SyncthingError) -> T {
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw .undecodable("\(T.self): \(error)") }
    }

    private func checked(_ method: String, _ path: String, _ query: [String: String] = [:], subpaths: [String] = [], body: JSONValue? = nil,
                         timeout: TimeInterval = 30) async throws(SyncthingError) -> Data {
        let (data, response) = try await send(method, path, query, subpaths: subpaths, body: body, timeout: timeout)
        if (200..<300).contains(response.statusCode) {
            if Self.isMigrationNotice(data) { throw .migratingDatabase }
            return data
        }
        let message = String(decoding: data.prefix(2000), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let isRefusal = [401, 403].contains(response.statusCode)
        if isRefusal, message.localizedCaseInsensitiveContains("host check") { throw .hostCheckFailed }
        if response.value(forHTTPHeaderField: "X-Syncthing-Id") == nil {
            guard isRefusal else { throw .notSyncthing }
            _ = try await identify() // Syncthing with a password, or another program?
        }
        throw isRefusal ? .unauthorized : .rejected(status: response.statusCode, message: message)
    }

    static func isMigrationNotice(_ data: Data) -> Bool {
        data.count < 4096 && String(decoding: data, as: UTF8.self).contains("Database migration in progress")
    }

    /// Folder IDs come from other devices. Escaping isn't enough: Syncthing resolves "x/../.." even then, and that's
    /// the address of the whole configuration.
    private func path(ofFolder id: String) throws(SyncthingError) -> String {
        guard !id.isEmpty, id != ".", id != "..", !id.contains("/"), !id.contains("\\"),
              let escaped = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_.~")))
        else { throw .rejected(status: 400, message: "“\(id)” isn’t a valid folder ID.") }
        return "/rest/config/folders/" + escaped
    }

    private func send(_ method: String, _ path: String, _ query: [String: String] = [:], subpaths: [String] = [], body: JSONValue? = nil,
                      showsKey: Bool = true, timeout: TimeInterval) async throws(SyncthingError) -> (Data, HTTPURLResponse) {
        guard var components = URLComponents(url: endpoint.url, resolvingAgainstBaseURL: false) else { throw .transport("Invalid address") }
        components.percentEncodedPath = path
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } + subpaths.map { URLQueryItem(name: "sub", value: $0) }
            // URLComponents leaves these alone. Syncthing reads "+" as a space and ignores a value with ";" in it.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacing("+", with: "%2B").replacing(";", with: "%3B")
        }
        guard let url = components.url else { throw .transport("Invalid address") }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        if showsKey { request.setValue(endpoint.apiKey, forHTTPHeaderField: "X-API-Key") }
        if let body {
            do { request.httpBody = try JSONEncoder().encode(body) } catch { throw .transport(error.localizedDescription) }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        do {
            let (data, response) = try await Self.session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw SyncthingError.notSyncthing }
            return (data, response)
        } catch let error as SyncthingError {
            throw error
        } catch let error as URLError {
            switch error.code {
            case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet: throw .notRunning
            case .timedOut: throw .timedOut
            case .cannotParseResponse, .badServerResponse: throw .notSyncthing
            default: throw .transport(error.localizedDescription)
            }
        } catch {
            throw .transport(error.localizedDescription)
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 8
        configuration.waitsForConnectivity = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 900
        // The daemon is on this Mac: a system-wide proxy must never see (or break) these requests.
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration, delegate: ConnectionRules(), delegateQueue: nil)
    }()
}

private final class ConnectionRules: NSObject, URLSessionTaskDelegate {
    /// Syncthing has no reason to redirect a request. Following along would repeat it, with its body and the API key, at
    /// a place nobody meant.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }

    /// Syncthing serves HTTPS with a certificate it signed itself. That is fine on loopback, where there is
    /// no network in between, and only there.
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              SyncthingEndpoint.isLoopback(host: challenge.protectionSpace.host),
              let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }
}
