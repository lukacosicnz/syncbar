import Foundation
import Testing
@testable import EngineKit

@Suite struct AgentPlistTests {
    private let sandbox: Sandbox
    private let paths: EnginePaths
    private var manager: EngineManager { EngineManager(paths: paths, launchd: FakeLaunchd().launchd) }

    init() throws {
        sandbox = try Sandbox()
        paths = sandbox.paths(label: "com.example.syncthing")
        try sandbox.writeFakeBinary()
    }

    @Test func saysExactlyWhatLaunchdShouldDo() throws {
        #expect(try manager.refreshPlist())
        let data = try Data(contentsOf: paths.agentPlist)
        let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary)
        let user = NSHomeDirectory()
        #expect(plist == [
            "Label": "com.example.syncthing",
            "ProgramArguments": [paths.binary.path, "serve", "--no-browser", "--home=\(paths.home.path)"],
            "EnvironmentVariables": ["STNORESTART": "1", "HOME": user],
            "RunAtLoad": true, "KeepAlive": ["SuccessfulExit": false], "ThrottleInterval": 10, "ExitTimeOut": 60, "ProcessType": "Standard",
            "StandardOutPath": paths.log.path, "StandardErrorPath": paths.log.path, "WorkingDirectory": user,
        ])
        #expect(String(decoding: data.prefix(5), as: UTF8.self) == "<?xml")
        #expect(paths.agentPlist.permissions == 0o644)
        #expect(sandbox.files(in: "LaunchAgents") == ["com.example.syncthing.plist"], "no drafts left behind")
    }

    @Test func pointsNowhereNearTheApp() throws {
        let standard = EnginePaths.standard(label: "com.example.syncthing")
        for path in AgentPlist(standard).programArguments + [standard.log.path] { #expect(!path.contains(".app/")) }
        #expect(standard.agentPlist.deletingLastPathComponent().standardizedFileURL == EngineDiscovery.agentsDirectory.standardizedFileURL)
    }

    @Test func onlyWritesWhenSomethingChanged() throws {
        #expect(try manager.refreshPlist())
        let before = try FileManager.default.attributesOfItem(atPath: paths.agentPlist.path)[.systemFileNumber] as? Int
        #expect(try !manager.refreshPlist())
        #expect(try FileManager.default.attributesOfItem(atPath: paths.agentPlist.path)[.systemFileNumber] as? Int == before)
    }

    @Test func repairsWhatLaunchdWouldTripOver() throws {
        for damage in [
            { try Data("nonsense".utf8).write(to: $0) },
            { chmod($0.path, 0o666) },
            { setxattr($0.path, "com.apple.quarantine", "0081;0;Safari;", 14, 0, 0) },
            { url in // An older version of the app wanted something else.
                let old = NSMutableDictionary(contentsOf: url)
                old?["LowPriorityIO"] = true
                try old?.write(to: url)
            },
        ] as [(URL) throws -> Void] {
            _ = try manager.refreshPlist()
            try damage(paths.agentPlist)
            #expect(try manager.refreshPlist())
            #expect(try !manager.refreshPlist())
            #expect(paths.agentPlist.permissions == 0o644 && !SafeFile.isQuarantined(paths.agentPlist))
        }
    }

    @Test func createsNoAgentWithoutABinary() throws {
        try FileManager.default.removeItem(at: paths.binary)
        #expect(try !manager.refreshPlist())
        #expect(!paths.agentPlist.exists && !manager.isInstalled)
    }

    @Test func reportsAFolderItMayNotWriteTo() throws {
        let folder = paths.agentPlist.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o555])
        #expect(throws: EngineError.notWritable(path: folder.path)) { try manager.refreshPlist() }
    }
}
