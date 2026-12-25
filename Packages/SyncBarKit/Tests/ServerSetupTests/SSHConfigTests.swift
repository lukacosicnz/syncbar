import Foundation
import Testing
@testable import ServerSetup

@Suite struct SSHConfigTests {
    private func hosts(_ files: [String: String]) throws -> [SSHHost] {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SSHConfigTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, content) in files {
            let file = folder.appending(path: name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.replacing("FOLDER", with: folder.path(percentEncoded: false)).utf8).write(to: file)
        }
        return SSHConfig.hosts(file: folder.appending(path: "config"))
    }

    @Test func listsConcreteHostsInOrder() throws {
        let found = try hosts(["config": """
            # Servers
            host crunch
            \tHostName 203.0.113.9
            \tPort 2678
            \tUser money

            Host web1 web2 *.example.com !web3 db?
              HostName=%h.example.com
            Host "with space" quoted # not this
              User = "sam"
            Host crunch
              User somebody-else
            """])
        #expect(found == [
            SSHHost(alias: "crunch", hostName: "203.0.113.9", user: "money"),
            SSHHost(alias: "web1", hostName: "web1.example.com"),
            SSHHost(alias: "web2", hostName: "web2.example.com"),
            SSHHost(alias: "with space", user: "sam"),
            SSHHost(alias: "quoted", user: "sam"),
        ])
    }

    @Test func appliesPatternsLikeSSHDoes() throws {
        let found = try hosts(["config": """
            User everyone
            Host box-1 box-2 other
            Host box-* !box-2
              User late
              HostName 192.0.2.1
            Match host other exec "true"
              User conditional
            Match ALL
              HostName fallback.example.com
            """])
        #expect(found == [
            SSHHost(alias: "box-1", hostName: "192.0.2.1", user: "everyone"),
            SSHHost(alias: "box-2", hostName: "fallback.example.com", user: "everyone"),
            SSHHost(alias: "other", hostName: "fallback.example.com", user: "everyone"),
        ])
    }

    @Test func followsIncludes() throws {
        let found = try hosts([
            "config": """
                Include FOLDER/absolute.conf
                include config.d/*.conf missing.conf
                Host last
                """,
            "absolute.conf": "Host first\n  User a\n",
            // Relative to the main folder even from in here, and in alphabetical order.
            "config.d/10-work.conf": "Include more/extra\nHost work\nHost work-2",
            "config.d/20-home.conf": "Host home first",
            "config.d/ignored.txt": "Host ignored",
            "more/extra": "Host extra\n  HostName 198.51.100.7\nInclude config",
        ])
        #expect(found.map(\.alias) == ["first", "extra", "work", "work-2", "home", "last"])
        #expect(found.first { $0.alias == "extra" }?.hostName == "198.51.100.7")
    }

    @Test func aFileIncludedForOneHostOnlyCountsForThatHost() throws {
        let found = try hosts([
            "config": "Host lab-*\n  Include lab\n  User after\nHost lab-1 desk\n",
            "lab": "Host lab-1 stray\n  User inside\nHost *\n  HostName lab.example.com\n",
        ])
        #expect(found == [
            SSHHost(alias: "lab-1", hostName: "lab.example.com", user: "inside"),
            SSHHost(alias: "desk"),
        ])
    }

    @Test func copesWithMissingAndOddFiles() throws {
        #expect(SSHConfig.hosts(file: URL(filePath: "/nonexistent/config")).isEmpty)
        #expect(try hosts(["config": "Host\nHostName\n=\n\"\nHost \"\"\nHost ok\r\n  User me\r\n"]) == [SSHHost(alias: "ok", user: "me")])
        #expect(try hosts(["config": "Include config\nInclude *\nHost a"]).map(\.alias) == ["a"])
    }

    @Test(arguments: [
        ("HostName example.com", ["example.com"]),
        ("HostName=example.com", ["example.com"]),
        ("  HostName  =  example.com  ", ["example.com"]),
        ("ProxyCommand ssh -W %h:%p a=b", ["ssh", "-W", "%h:%p", "a=b"]),
        (#"IdentityFile "~/My Keys/id" 'x y'"#, ["~/My Keys/id", "x y"]),
        (#"Host a\ b c\"d"#, ["a b", "c\"d"]),
        ("Host a#b #c d", ["a#b"]),
        ("Host \"\"", [""]),
    ])
    func splitsLines(_ line: String, _ arguments: [String]) throws {
        #expect(try #require(SSHConfig.parse(line)).arguments == arguments)
    }
}

@Suite struct SSHTargetTests {
    @Test(arguments: [
        ("homebox", "homebox", nil),
        ("  root@203.0.113.5\n", "root@203.0.113.5", nil),
        ("root@example.com:2222", "root@example.com", 2222),
        ("ssh -p 2222 root@example.com", "root@example.com", 2222),
        ("ssh root@example.com -p2222", "root@example.com", 2222),
        ("ssh -l root example.com", "root@example.com", nil),
        ("ssh://sam@example.com:2222/", "sam@example.com", 2222),
        ("me@company.com@example.com", "me@company.com@example.com", nil),
        ("root@2001:db8::1", "root@2001:db8::1", nil),
        ("root@[2001:db8::1]:2222", "root@2001:db8::1", 2222),
        ("[2001:db8::1]", "2001:db8::1", nil),
    ] as [(String, String, Int?)])
    func readsWhatPeoplePaste(_ input: String, _ destination: String, _ port: Int?) {
        #expect(SSHTarget(parsing: input) == SSHTarget(destination: destination, port: port))
    }

    @Test(arguments: [
        "", " ", "-oProxyCommand=id", "root@-oProxyCommand=id", "-v root@example.com", "ssh -i key.pem root@example.com", "@example.com", "root@",
        "https://example.com", "example.com:0", "example.com:99999", "example.com:http", "two words", "-p 22", "a\u{0}b", "-l -oX=y example.com",
    ])
    func rejectsWhatSSHCouldMisread(_ input: String) {
        #expect(SSHTarget(parsing: input) == nil)
        #expect(throws: ServerSetupError.self) { try SSHTarget(destination: input).resolved() }
    }

    @Test func anExplicitPortWins() throws {
        #expect(try SSHTarget(destination: "a:2222", port: 22).resolved() == SSHTarget(destination: "a", port: 22))
        #expect(try SSHTarget(destination: "a:2222").resolved() == SSHTarget(destination: "a", port: 2222))
    }
}
