import Foundation
import Testing
@testable import SyncCore

/// Diagnostics end up in public bug reports.
@Suite struct RedactorTests {
    private func redact(_ text: String) throws -> String {
        var state = DaemonState()
        state.status = try Wire.status()
        state.configuration = try Wire.decode("""
        {"folders":[{"id":"abcde-12345","label":"Taxes","path":"/Users/me/Papers","devices":[]},{"id":"fghij-12345","label":"Our Divorce","path":"/Users/me/Papers/Lawyer","devices":[]},
                    {"id":"klmno-12345","label":"","path":"~/Therapy/","devices":[{"deviceID":"\(Wire.server)","encryptionPassword":"horse battery"}]}],
         "devices":[{"deviceID":"\(Wire.server)","name":"pi","addresses":["tcp://home.example.com:22000","dynamic"]}],"options":{},"gui":{}}
        """)
        return Redactor(state: state, home: URL(filePath: "/nonexistent"), hosts: ["backup.example.org"], secrets: ["qFX3kL9", ""]).redact(text)
    }

    @Test(arguments: [
        ("INF Ready to synchronize (folder.label=Taxes folder.id=abcde-12345 folder.type=sendreceive log.pkg=model)", "INF Ready to synchronize (folder.label=<folder 1> folder.id=abcde-12345 folder.type=sendreceive log.pkg=model)"),
        (#"WRN Failed (folder.label="Our Divorce" folder.id=fghij-12345 path=a.pdf)"#, #"WRN Failed (folder.label="<folder 2>" folder.id=fghij-12345 path=a.pdf)"#),
        ("open /Users/me/Papers/Lawyer/a.pdf: denied", "open <folder 2>/a.pdf: denied"),
        ("open /Users/me/Therapy/a.pdf, ~/Therapy/b.pdf or /Users/me/Therapy", "open <folder 3>/a.pdf, <folder 3>/b.pdf or <folder 3>"),
        ("with qFX3kL9 and “horse battery”", "with <secret> and “<secret>”"),
        (#"INF Folder offered (label="Somebody Else's" id=xyz name=laptop)"#, #"INF Folder offered (label=<name> id=xyz name=<name>)"#),
        ("pi is offline, which is piquant for pi.", "<CLV65TA> is offline, which is piquant for <CLV65TA>."),
        ("dialing tcp://home.example.com:22000 and backup.example.org", "dialing tcp://<server address>:22000 and <server address>"),
        ("from 203.0.113.9:22000 to 127.0.0.1:8384", "from 203.x.x.x:22000 to 127.0.0.1:8384"),
        ("from [2001:db8:85a3::8a2e:370:7334]:22000 to [::1]:8384", "from [<IPv6 address>]:22000 to [::1]:8384"),
        ("reached fe80::1c2b:3aff:fe4d:5e6f%en0, then 2001:db8::1.", "reached <IPv6 address>%en0, then <IPv6 address>."),
        ("mapped ::ffff:203.0.113.9 at 2026-12-25 12:34:56", "mapped <IPv6 address> at 2026-12-25 12:34:56"),
        ("device \(Wire.server) or \(Wire.me)", "device CLV65TA-… or MITNKHL-…"),
    ])
    func leavesOutNamesAndAddresses(_ line: String, _ expected: String) throws { #expect(try redact(line) == expected) }
}
