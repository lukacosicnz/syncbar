import Foundation
import Testing
@testable import ServerSetup

@Suite struct LinuxReleaseTests {
    private static let checksum = "7482A95771C7AC7ADF1B59DD1C471CA11AB54387C35557A209D09A7B363DCDA4"

    private func release(_ assets: String..., version: String = "v2.2.0") throws -> LinuxRelease {
        try LinuxRelease(gitHubResponse: Data(#"{"tag_name": "\#(version)", "draft": false, "assets": [\#(assets.joined(separator: ","))]}"#.utf8))
    }

    private func asset(_ name: String, digest: String = "\"sha256:\(checksum)\"") -> String {
        #"{"name": "\#(name)", "size": 14369964, "digest": \#(digest), "state": "uploaded", "browser_download_url": "https://elsewhere.example.com/\#(name)"}"#
    }

    @Test func picksTheRightFiles() throws {
        let release = try release(
            asset("sha256sum.txt.asc"), asset("syncthing-freebsd-amd64-v2.2.0.tar.gz"), asset("syncthing-linux-amd64-v2.2.0.tar.gz"),
            asset("syncthing-linux-arm-v2.2.0.tar.gz"), asset("syncthing-linux-arm64-v2.2.0.tar.gz"), asset("syncthing-macos-universal-v2.2.0.zip"),
            asset("syncthing_2.2.0_amd64.deb"))
        #expect(release.version == "v2.2.0")
        #expect(release.assets.keys.sorted() == ["linux-amd64", "linux-arm", "linux-arm64", "macos-universal"])
        // Always from Syncthing's own page, wherever the answer points to.
        #expect(release.assets["linux-arm"] == .init(url: try #require(URL(string: "https://github.com/syncthing/syncthing/releases/download/v2.2.0/syncthing-linux-arm-v2.2.0.tar.gz")),
                                                     sha256: Self.checksum.lowercased(), size: 14_369_964))
    }

    @Test func ignoresFilesThatCannotBeVerified() throws {
        let good = asset("syncthing-linux-386-v2.2.0.tar.gz")
        for bad in [asset("syncthing-linux-amd64-v2.2.0.tar.gz", digest: "null"), asset("syncthing-linux-amd64-v2.2.0.tar.gz", digest: "\"md5:abc\""),
                    asset("syncthing-linux-amd64-v2.2.0.tar.gz", digest: "\"sha256:'; echo oops '\"")] {
            #expect(try release(good, bad).assets.keys.sorted() == ["linux-386"])
            #expect(throws: LinuxRelease.LookupError.noAssets) { try release(bad) }
        }
    }

    /// The version ends up in the script, and in the address of the download.
    @Test(arguments: [("v2.2.0", true), ("v10.0.12-rc.3", true), ("v2.2.0\\nid", false), ("v2.2.0 ", false), ("2.2.0", false), ("v2.2", false), ("v2.2.0-../../x", false), ("v٢.2.0", false), ("", false)])
    func onlyAcceptsRealVersions(_ version: String, _ isReal: Bool) throws {
        let asset = asset("syncthing-linux-amd64-\(version).tar.gz")
        if isReal {
            #expect(try release(asset, version: version).version == version)
        } else {
            #expect(throws: LinuxRelease.LookupError.noAssets) { try release(asset, version: version) }
        }
    }

    @Test func theBundledReleaseIsComplete() throws {
        #expect(LinuxRelease.bundled.assets.keys.sorted() == LinuxRelease.platforms.sorted())
        for (platform, asset) in LinuxRelease.bundled.assets {
            #expect(asset.sha256.wholeMatch(of: /[0-9a-f]{64}/) != nil)
            #expect(asset.url.absoluteString.contains("/\(LinuxRelease.bundled.version)/syncthing-\(platform)-\(LinuxRelease.bundled.version)."))
        }
        #expect(Set(LinuxRelease.bundled.assets.values.map(\.sha256)).count == LinuxRelease.platforms.count)
    }
}

@Suite struct ServerRouteTests {
    private func route(_ configuration: String) -> ServerRoute { ServerRoute(sshConfiguration: configuration.components(separatedBy: "\n")) }

    @Test func buildsAddressesFromTheRealHostName() {
        let route = route("user agent\nhostname homebox.example.net\nport 22\nproxyusefdpass no")
        #expect(route.addresses(tcp: 22000, quic: 22001) == ["tcp://homebox.example.net:22000", "quic://homebox.example.net:22001", "dynamic"])
        #expect(route.addresses(tcp: 22000, quic: nil) == ["tcp://homebox.example.net:22000", "dynamic"])
        #expect(route.addresses(tcp: nil, quic: nil) == ["dynamic"])
    }

    @Test func writesIPv6AddressesInBrackets() {
        #expect(route("hostname 2001:db8::1").addresses(tcp: 22000, quic: nil) == ["tcp://[2001:db8::1]:22000", "dynamic"])
        #expect(route("hostname [2001:db8::1]").addresses(tcp: 22000, quic: nil) == ["tcp://[2001:db8::1]:22000", "dynamic"])
        #expect(route("hostname fe80::1%en0").addresses(tcp: 22000, quic: nil) == ["tcp://[fe80::1%25en0]:22000", "dynamic"])
    }

    @Test(arguments: ["hostname x\nproxyjump bastion", "hostname x\nproxycommand cloudflared access ssh", "hostname 127.0.0.1\nport 2222", "hostname localhost", "hostname ::1", ""])
    func reliesOnDiscoveryWhereSSHTakesADetour(_ configuration: String) async {
        #expect(route(configuration).addresses(tcp: 22000, quic: 22000) == ["dynamic"])
        #expect(await !route(configuration).reaches(port: 22))
    }

    @Test func explicitlyNoProxyIsNoProxy() {
        #expect(route("hostname x\nproxyjump none\nproxycommand none").host == "x")
    }

    @Test func givesTheCommandForTheFirewallThatIsThere() {
        func advice(_ firewall: String?, isRoot: Bool = false) -> String { ServerRoute.firewallAdvice(tcp: 22000, quic: 22001, firewall: firewall, isRoot: isRoot) }
        #expect(advice("ufw").hasSuffix(": sudo ufw allow 22000/tcp && sudo ufw allow 22001/udp"))
        #expect(advice("ufw", isRoot: true).hasSuffix(": ufw allow 22000/tcp && ufw allow 22001/udp"))
        #expect(advice("firewalld").hasSuffix(": sudo firewall-cmd --permanent --add-port=22000/tcp --add-port=22001/udp && sudo firewall-cmd --reload"))
        #expect(advice(nil).contains("hosting provider"))
        #expect(advice("").contains("Open port 22000 for TCP and port 22001 for UDP"))
    }
}
