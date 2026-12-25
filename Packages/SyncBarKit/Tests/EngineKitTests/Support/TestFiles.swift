import Foundation
@testable import EngineKit

/// Some tests need the real thing, and are skipped without it:
///
///     SYNCBAR_TEST_SYNCTHING=/path/to/syncthing            the official binary, only ever copied
///     SYNCBAR_TEST_RELEASE_ZIP=/path/to/syncthing-….zip    the official macOS download of the same version
///     SYNCBAR_TEST_LAUNCHD=/path/to/some/folder            runs a real launch agent from in there, see `LiveTests`
enum Official {
    static let binary = file("SYNCBAR_TEST_SYNCTHING")
    static let archive = file("SYNCBAR_TEST_RELEASE_ZIP")
    static let launchdFolder = file("SYNCBAR_TEST_LAUNCHD")

    private static func file(_ variable: String) -> URL? { ProcessInfo.processInfo.environment[variable].map { URL(filePath: $0) } }
}

/// A folder of its own for one test, gone afterwards.
final class Sandbox: Sendable {
    let folder: URL

    init(in parent: URL = FileManager.default.temporaryDirectory) throws {
        folder = parent.resolvingSymlinksInPath().appending(path: "enginekit-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    func callAsFunction(_ path: String) -> URL { folder.appending(path: path) }

    @discardableResult
    func write(_ text: String, to path: String) throws -> URL {
        let file = self(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        return file
    }

    /// An installation that lives entirely in this folder.
    var paths: EnginePaths { paths(label: "test.\(UUID().uuidString)") }
    func paths(label: String) -> EnginePaths {
        EnginePaths(label: label, home: self("home"), binary: self("Engine/syncthing"), agentPlist: self("LaunchAgents/\(label).plist"), log: self("Logs/syncthing.log"))
    }

    /// The plist of some launch agent.
    @discardableResult
    func writeAgent(_ label: String, arguments: [String] = ["/usr/bin/true"], environment: [String: String] = [:], fileName: String? = nil, more: [String: Any] = [:]) throws -> URL {
        let plist = more.merging(["Label": label, "ProgramArguments": arguments, "EnvironmentVariables": environment]) { $1 }
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        return try write(String(decoding: data, as: UTF8.self), to: "LaunchAgents/\(fileName ?? label).plist")
    }

    /// Something that behaves like a binary as far as `--version` and `generate` go.
    func writeFakeBinary(version: String = "v2.2.0", to path: String = "Engine/syncthing") throws {
        let file = try write("""
        #!/bin/sh
        case "$1" in
        --version) echo 'syncthing \(version) "Hafnium Hornet" (go1.27.4 darwin-arm64) builder@github.syncthing.net 2026-12-08 09:51:34 UTC';;
        *) exit 1;;
        esac
        """, to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    func files(in path: String = "") -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path.isEmpty ? folder.path : self(path).path)) ?? []).sorted()
    }
}

extension URL {
    var text: String? { try? String(contentsOf: self, encoding: .utf8) }
    var exists: Bool { FileManager.default.fileExists(atPath: path) }
    var permissions: Int? { (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? Int }
}

/// A configuration like the one Syncthing generates, shortened to what matters here.
func configuration(guiAddress: String = "127.0.0.1:8384", apiKey: String = "abc123") -> String {
    """
    <configuration version="52">
        <gui enabled="true" tls="false" sendBasicAuthPrompt="false">
            <address>\(guiAddress)</address>
            <apikey>\(apiKey)</apikey>
        </gui>
        <options>
            <startBrowser>true</startBrowser>
        </options>
    </configuration>
    """
}
