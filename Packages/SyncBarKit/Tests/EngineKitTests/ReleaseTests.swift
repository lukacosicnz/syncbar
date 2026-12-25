import Foundation
import Testing
@testable import EngineKit

@Suite struct ReleaseFeedTests {
    private let hash = "1bba6d628e0a5598aa24422ab9ccd0045f2bbfdd136468995991848085e3ea08"

    @Test func picksTheUniversalMacBuild() throws {
        let base = "https://github.com/syncthing/syncthing/releases/download/v2.2.0/"
        let json = releaseDescription(assets: [
            ("compat.json", 112, "null", base + "compat.json"),
            ("syncthing-linux-amd64-v2.2.0.tar.gz", 14_369_964, #""sha256:\#(String(repeating: "a", count: 64))""#, base + "syncthing-linux-amd64-v2.2.0.tar.gz"),
            ("syncthing-macos-arm64-v2.2.0.zip", 13_683_397, #""sha256:\#(String(repeating: "b", count: 64))""#, base + "syncthing-macos-arm64-v2.2.0.zip"),
            ("syncthing-macos-universal-v2.2.0.zip", 28_892_994, #""sha256:\#(hash.uppercased())""#, base + "syncthing-macos-universal-v2.2.0.zip"),
        ])
        let release = try ReleaseFeed.release(from: Data(json.utf8))
        let url = try #require(URL(string: base + "syncthing-macos-universal-v2.2.0.zip"))
        #expect(release == EngineRelease(version: "v2.2.0", url: url, size: 28_892_994, sha256: hash))
    }

    @Test(arguments: [
        ("<html>Sign in to Café Wi-Fi</html>", "couldn’t be read"),
        (releaseDescription(assets: []), "isn’t available for Macs yet"),
        (releaseDescription(assets: [("syncthing-macos-universal-v2.2.0.zip", 1, "null", "https://example.com/a.zip")]), "doesn’t list a checksum"),
        (releaseDescription(assets: [("syncthing-macos-universal-v2.2.0.zip", 1, #""md5:abc""#, "https://example.com/a.zip")]), "doesn’t list a checksum"),
    ])
    func explainsWhatIsMissing(_ answer: String, _ explanation: String) {
        let error = #expect(throws: EngineError.self) { try ReleaseFeed.release(from: Data(answer.utf8)) }
        #expect(error?.localizedDescription.contains(explanation) == true)
    }
}

@Suite struct EngineVersionTests {
    @Test func ordersReleases() throws {
        let ascending = ["v1.30.0", "v2.0.0-beta.1", "v2.0.0-rc.2", "v2.0.0-rc.10", "v2.0.0-rc.10.1", "v2.0.0", "v2.0.3", "v2.0.10", "v2.2.0-dev.5.gabcdef", "v2.2.0", "v2.10.0", "v3.0"]
        let versions = try ascending.map { try #require(EngineVersion($0)) }
        #expect(versions == versions.shuffled().sorted())
        #expect(zip(versions, versions.dropFirst()).allSatisfy { $0 < $1 && !($1 < $0) && $0 != $1 })
    }
    @Test func readsVariations() {
        #expect(EngineVersion("2.2.0") == EngineVersion("v2.2.0"))
        #expect(EngineVersion("v2.2.0+17-gabc") == EngineVersion("v2.2.0"))
        for nonsense in ["", "v", "unknown-dev", "v2.x", "latest"] { #expect(EngineVersion(nonsense) == nil) }
    }
}

@Suite struct ErrorTextTests {
    private static let all: [EngineError] = [.offline, .cancelled, .diskFull, .downloadFailed("GitHub answered with an error (503)."), .checksumMismatch, .untrustedSignature("It isn’t signed at all."),
                                             .notWritable(path: NSHomeDirectory() + "/Library/LaunchAgents"), .blockedInSystemSettings, .launchFailed("launchd says no."), .didNotStop, .configurationFailed("It’s damaged.")]

    @Test(arguments: all) func speaksPlainly(_ error: EngineError) throws {
        let texts = [try #require(error.errorDescription), try #require(error.recoverySuggestion)]
        #expect(error.localizedDescription == texts[0])
        for text in texts {
            #expect(text.hasSuffix(".") && !text.contains("'") && !text.contains("\"") && !text.contains("!") && !text.contains(NSHomeDirectory()))
        }
    }
    @Test func keepsTheSpecificReason() {
        #expect(EngineError.downloadFailed("GitHub answered with an error (503).").localizedDescription.contains("503"))
        #expect(EngineError.diskFull.localizedDescription.contains("free space") && EngineError.diskFull.recoverySuggestion?.contains("room") == true)
        #expect(!EngineError.cancelled.localizedDescription.contains("couldn’t"), "it was no failure")
        #expect(EngineError.notWritable(path: NSHomeDirectory() + "/Library/LaunchAgents").localizedDescription.contains("“~/Library/LaunchAgents”"))
    }
}
