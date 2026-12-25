import Foundation

/// GitHub's description of the latest Syncthing release.
enum ReleaseFeed {
    static let address = "https://api.github.com/repos/syncthing/syncthing/releases/latest"

    private struct Release: Decodable {
        struct Asset: Decodable {
            var name: String
            var size: Int64
            /// `sha256:<hex>`, computed by GitHub when the file was uploaded.
            var digest: String?
            var browser_download_url: URL
        }
        var tag_name: String
        var assets: [Asset]
    }

    /// Picks the build for Macs that runs on Apple silicon and Intel alike.
    static func release(from data: Data) throws(EngineError) -> EngineRelease {
        let release: Release
        do { release = try JSONDecoder().decode(Release.self, from: data) } catch {
            throw .downloadFailed("GitHub’s list of releases couldn’t be read.")
        }
        guard let asset = release.assets.first(where: { $0.name == "syncthing-macos-universal-\(release.tag_name).zip" }) else {
            throw .downloadFailed("Version \(release.tag_name) isn’t available for Macs yet.")
        }
        guard let digest = asset.digest, let hash = digest.wholeMatch(of: /sha256:([0-9a-fA-F]{64})/) else {
            throw .downloadFailed("GitHub doesn’t list a checksum for version \(release.tag_name), so it couldn’t be verified.")
        }
        return EngineRelease(version: release.tag_name, url: asset.browser_download_url, size: asset.size, sha256: hash.1.lowercased())
    }
}
