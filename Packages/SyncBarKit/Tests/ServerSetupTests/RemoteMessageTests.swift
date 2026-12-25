import Foundation
import Testing
@testable import ServerSetup

@Suite struct RemoteMessageTests {
    private static let mark = "syncbar-3f9k"

    @Test(arguments: [
        ("begin install", .began(.install)),
        ("finish connect Ubuntu 26.04.1 LTS, x86-64", .finished(.connect, "Ubuntu 26.04.1 LTS, x86-64")),
        ("finish start ", .finished(.start, "")),
        ("warn Folders go to “/srv/data”.", .warning("Folders go to “/srv/data”.")),
        ("fact base ~/My Folder", .fact(name: "base", value: "~/My Folder")),
        ("fact firewall ", .fact(name: "firewall", value: "")),
        ("fail other Something  odd", .failed(kind: "other", message: "Something  odd")),
        ("fail checksum ", .failed(kind: "checksum", message: "")),
        ("send linux-arm64", .send(platform: "linux-arm64")),
        ("alive ", .alive),
        ("end ", .end),
    ] as [(String, RemoteMessage)])
    func readsMessages(_ text: String, _ message: RemoteMessage) {
        let parsed = RemoteMessage.parse("\(Self.mark) \(text)", mark: Self.mark)
        #expect(parsed.message == message)
        #expect(parsed.noise == nil)
    }

    @Test(arguments: [
        "Welcome to Ubuntu 26.04.1 LTS",
        "begin install",
        "syncbar-0000 begin install",
        "syncbar-3f9k",
        "syncbar-3f9k dance now",
        "syncbar-3f9k begin nonsense",
    ])
    func everythingElseIsNoise(_ line: String) {
        let parsed = RemoteMessage.parse(line, mark: Self.mark)
        #expect(parsed.message == nil)
        #expect(parsed.noise == line)
    }

    @Test func findsAMessageBehindUnfinishedOutput() {
        let parsed = RemoteMessage.parse("Last login: today \(Self.mark) begin configure", mark: Self.mark)
        #expect(parsed.noise == "Last login: today ")
        #expect(parsed.message == .began(.configure))
    }

    @Test func cleansTerminalOutput() {
        #expect(RemoteMessage.printable("\u{1B}[1;32mgreen\u{1B}[0m \u{1B}]0;title\u{07}text\u{08}") == "green text")
        #expect(RemoteMessage.printable("\u{1B}[2J \t ") == nil)
        #expect(RemoteMessage.printable("") == nil)
        #expect(RemoteMessage.printable("Zürich 日本 👩‍💻👍🏽") == "Zürich 日本 👩‍💻👍🏽")
        #expect(RemoteMessage.printable(String(repeating: "x", count: 5000))?.count == 2001)
    }

    @Test func marksAreDifferentEveryTime() {
        let marks = (0..<100).map { _ in RemoteMessage.randomMark() }
        #expect(Set(marks).count == 100)
        #expect(marks.allSatisfy { $0.wholeMatch(of: /syncbar-[0-9a-z]+/) != nil })
    }

    @Test func putsLinesBackTogether() {
        var buffer = LineBuffer()
        let bytes = Array("Grüße\r\n\nzwei 👋\nrest".utf8)
        // One byte at a time splits every character that has more than one.
        #expect(bytes.flatMap { buffer.append([$0]) } == ["Grüße", "", "zwei 👋"])
        #expect(buffer.rest() == "rest")
        #expect(buffer.rest() == nil)
        #expect(buffer.append(bytes) == ["Grüße", "", "zwei 👋"])
    }
}
