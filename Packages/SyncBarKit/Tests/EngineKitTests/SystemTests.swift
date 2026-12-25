import Foundation
import Testing
@testable import EngineKit

@Suite struct CommandTests {
    private func shell(_ script: String, timeout: TimeInterval = 20) async -> Command.Output {
        await Command.run(Command(program: "/bin/sh", arguments: ["-c", script], timeout: timeout))
    }

    @Test func returnsStatusAndBothStreamsInOrder() async {
        #expect(await shell("echo out; echo err >&2; echo again; exit 7") == .init(status: 7, text: "out\nerr\nagain\n"))
        #expect(await shell("kill -9 $$").status == 137)
        #expect(await Command.run(Command(program: "/nowhere", arguments: [])).status == Command.cannotRun)
    }

    @Test func doesNotChokeOnALotOfOutput() async {
        // Far more than fits into a pipe, on both streams.
        let result = await shell("head -c 3000000 /dev/zero | tr '\\0' x; head -c 3000000 /dev/zero | tr '\\0' y >&2")
        #expect(result.succeeded && result.text.utf8.count == 6_000_000)
    }

    @Test func endsWhatHangs() async {
        let start = ContinuousClock.now
        let result = await shell("exec sleep 30", timeout: 0.3)
        #expect(result.status == 137, "killed")
        #expect(start.duration(to: .now) < .seconds(20))
    }

    @Test func survivesCancellationAndCrowds() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await shell("sleep 0.2; echo done")
        }
        #expect(await task.value.text == "done\n")
        await withTaskGroup(of: Int32.self) { group in
            for code in 0..<40 { group.addTask { await shell("sleep 0.1; exit \(code)").status } }
            var codes = Set<Int32>()
            for await code in group { codes.insert(code) }
            #expect(codes == Set(0..<40))
        }
    }

    @Test func keepsSyncthingVariablesToItself() async {
        #expect(Command.withoutSyncthingVariables(["STHOMEDIR": "/somewhere/else", "HOME": "/Users/sam"]) == ["HOME": "/Users/sam"])
        #expect(await shell("echo \"${HOME:+home}\"").text == "home\n")
    }
}

@Suite struct FreePortTests {
    @Test(arguments: ["127.0.0.1", "0.0.0.0", "::1", "::"]) func noticesEveryKindOfListener(_ host: String) throws {
        let listener = try Listener(on: host)
        defer { listener.close() }
        #expect(!FreePort.isFree(listener.port))
        #expect(FreePort.find(avoiding: nil, in: listener.port...listener.port) == nil)
    }

    @Test func avoidsTheOneThatIsInTheWay() throws {
        let port = try #require(FreePort.find(avoiding: nil))
        #expect((8385...8484).contains(port))
        #expect(FreePort.find(avoiding: port, in: port...port) == nil)
        #expect(!FreePort.isFree(0x10000) && !FreePort.isFree(-1))
    }
}

@Suite struct SafeFileTests {
    @Test func writesCompletelyOrNotAtAll() throws {
        let sandbox = try Sandbox()
        let file = try sandbox.write("old", to: "config.xml")
        chmod(file.path, 0o644)
        try SafeFile.write(Data("new".utf8), to: file, mode: 0o600)
        #expect(file.text == "new" && file.permissions == 0o600 && sandbox.files() == ["config.xml"])

        chmod(sandbox.folder.path, 0o500)
        defer { chmod(sandbox.folder.path, 0o700) }
        #expect(throws: EngineError.notWritable(path: sandbox.folder.path)) { try SafeFile.write(Data("newer".utf8), to: file, mode: 0o600) }
        #expect(file.text == "new")
    }

    @Test func deletingNothingIsFine() throws {
        let sandbox = try Sandbox()
        try SafeFile.delete(sandbox("nowhere"))
        try sandbox.write("x", to: "folder/file")
        chmod(sandbox("folder").path, 0o500)
        defer { chmod(sandbox("folder").path, 0o700) }
        #expect(throws: EngineError.notWritable(path: sandbox("folder/file").path)) { try SafeFile.delete(sandbox("folder/file")) }
    }
}
