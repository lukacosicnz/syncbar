import Foundation

/// A release of Syncthing for servers: where to get it, and the checksum that proves it's the real one.
///
/// The Mac looks this up and hands it to the server, which then needs neither an API client nor a JSON
/// parser, only `curl` or `wget`. For Macs in the role of the server there's the macOS build as well.
public struct LinuxRelease: Sendable, Hashable, Codable {
    public struct Asset: Sendable, Hashable, Codable {
        public var url: URL
        /// Lowercase hex.
        public var sha256: String
        public var size: Int64
        public init(url: URL, sha256: String, size: Int64) {
            self.url = url
            self.sha256 = sha256
            self.size = size
        }
    }

    /// As Syncthing reports it, e.g. `v2.2.0`.
    public var version: String
    /// By the platform in the name of the file, e.g. `linux-amd64`. See `platforms`.
    public var assets: [String: Asset]

    public init(version: String, assets: [String: Asset]) {
        self.version = version
        self.assets = assets
    }

    /// Everything the setup can install on. `linux-arm` is built for ARMv5 and runs on anything newer.
    public static let platforms = ["linux-amd64", "linux-arm64", "linux-arm", "linux-386", "linux-riscv64", "macos-universal"]

    public enum LookupError: Error, Equatable, Sendable {
        case unexpectedStatus(Int)
        /// The answer has none of the downloads we need.
        case noAssets
    }

    /// Asks GitHub for the current release.
    public static func latest() async throws -> LinuxRelease {
        guard let url = URL(string: "https://api.github.com/repos/syncthing/syncthing/releases/latest") else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadRevalidatingCacheData, timeoutInterval: 10)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("SyncBar", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw LookupError.unexpectedStatus(status) }
        return try LinuxRelease(gitHubResponse: data)
    }

    init(gitHubResponse data: Data) throws {
        struct Response: Decodable {
            struct Asset: Decodable {
                var name: String
                var size: Int64
                var digest: String?
            }
            var tag_name: String
            var assets: [Asset]
        }
        let response = try JSONDecoder().decode(Response.self, from: data)
        // It becomes part of a script and of addresses.
        guard response.tag_name.wholeMatch(of: /v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?/) != nil else { throw LookupError.noAssets }
        var assets: [String: Asset] = [:]
        for platform in Self.platforms {
            let name = "syncthing-\(platform)-\(response.tag_name).\(platform.hasPrefix("macos") ? "zip" : "tar.gz")"
            // Without a checksum there's no telling what was downloaded, so such a file is no use.
            guard let asset = response.assets.first(where: { $0.name == name }), let url = Self.address(of: name, version: response.tag_name),
                  let digest = asset.digest?.lowercased(), digest.hasPrefix("sha256:") else { continue }
            let checksum = String(digest.dropFirst("sha256:".count))
            guard checksum.count == 64, checksum.allSatisfy(\.isHexDigit) else { continue }
            assets[platform] = Asset(url: url, sha256: checksum, size: asset.size)
        }
        guard !assets.isEmpty else { throw LookupError.noAssets }
        self.init(version: response.tag_name, assets: assets)
    }

    /// Where GitHub keeps the files of a release. Not taken from its answer, so that nothing but Syncthing's own page
    /// can ever be the source.
    private static func address(of name: String, version: String) -> URL? {
        URL(string: "https://github.com/syncthing/syncthing/releases/download/\(version)/\(name)")
    }

    /// Downloads a build on this Mac, to be sent on to a server that can't do it. The server checks the
    /// checksum either way.
    func download(_ platform: String) async throws(ServerSetupError) -> Data {
        guard let asset = assets[platform] else { throw .downloadFailed("Syncthing \(version) isn’t available for this kind of server.") }
        do {
            let (data, response) = try await URLSession.shared.data(for: URLRequest(url: asset.url, timeoutInterval: 60))
            if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
                throw ServerSetupError.downloadFailed("GitHub answered with error \(status).")
            }
            return data
        } catch let error as ServerSetupError {
            throw error
        } catch {
            throw Task.isCancelled ? .cancelled : .downloadFailed(error.localizedDescription)
        }
    }

    /// The release that was current when this was written. GitHub answers anonymous questions only a few
    /// times an hour per address, while the downloads themselves aren't limited. Syncthing updates
    /// itself afterwards, so starting out with an older version does no harm.
    public static let bundled = LinuxRelease(version: "v2.2.0", assets: [
        "linux-amd64": bundledAsset("linux-amd64", ".tar.gz", 14_369_964, "7482a95771c7ac7adf1b59dd1c471ca11ab54387c35557a209d09a7b363dcda4"),
        "linux-arm64": bundledAsset("linux-arm64", ".tar.gz", 13_157_792, "b318c3e4952685cc339587a5039a704e5f6c74fe39dd734b5623306f83ae4a36"),
        "linux-arm": bundledAsset("linux-arm", ".tar.gz", 13_682_333, "0a847131e3e4f7667c4b4850c92efd89956252173e6b10a8c214cd1fbf5a02aa"),
        "linux-386": bundledAsset("linux-386", ".tar.gz", 13_799_486, "730db9d91715ffe7248b71f37edf2c7db500e20ca04c272e5a7359a44d1ef8ee"),
        "linux-riscv64": bundledAsset("linux-riscv64", ".tar.gz", 13_653_520, "32fdb6585038e7f56bd6211888a1a160fa120c0ba89ccd2a2e20bc7b0f22cc66"),
        "macos-universal": bundledAsset("macos-universal", ".zip", 28_892_994, "1bba6d628e0a5598aa24422ab9ccd0045f2bbfdd136468995991848085e3ea08"),
    ].compactMapValues { $0 })

    private static func bundledAsset(_ platform: String, _ ending: String, _ size: Int64, _ sha256: String) -> Asset? {
        address(of: "syncthing-\(platform)-v2.2.0\(ending)", version: "v2.2.0").map { Asset(url: $0, sha256: sha256, size: size) }
    }
}
