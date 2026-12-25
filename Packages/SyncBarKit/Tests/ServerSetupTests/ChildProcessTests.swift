import Foundation
import Testing
@testable import ServerSetup

@Suite struct ChildProcessTests {
    private let shell = URL(filePath: "/bin/sh")

    @Test func deliversEverythingItPrinted() async throws {
        let result = try #require(await ChildProcess.result(of: shell, ["-c", "echo one; echo ignored >&2; printf 'two\\r\\n\\nlast'; exit 3"]))
        #expect(result.status == 3)
        #expect(result.lines == ["one", "two", "", "last"])
        #expect(await ChildProcess.result(of: URL(filePath: "/nonexistent"), []) == nil)
    }

    /// Half an answer could be misunderstood.
    @Test func hasNoResultIfItTakesTooLong() async {
        #expect(await ChildProcess.result(of: shell, ["-c", "echo half; exec sleep 30"], timeout: .milliseconds(300)) == nil)
    }

    @Test func isSentWhatItReads() async throws {
        let process = try ChildProcess(shell, ["-c", "read line; echo \"got $line\"; cat >/dev/null; exec sleep 30"])
        #expect(await process.send(Data("something\n".utf8)))
        for await output in process.output {
            #expect(output == .line("got something"))
            process.terminate()
        }
        #expect(process.wasTerminated)
        #expect(await !process.send(Data("more\n".utf8)))
    }
}
