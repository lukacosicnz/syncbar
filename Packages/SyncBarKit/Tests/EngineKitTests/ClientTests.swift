import Foundation
import SyncthingKit
import Testing
@testable import EngineKit

// `SyncthingClient` on the wire. These tests are here because of the server and the daemon they need.

@Suite struct ClientRequestTests {
    private func client(_ server: LoopbackServer) throws -> SyncthingClient {
        SyncthingClient(endpoint: SyncthingEndpoint(url: try #require(URL(string: server.address)), apiKey: "very-secret"))
    }

    @Test func asksWhoIsThereWithoutShowingTheKey() async throws {
        let server = try await LoopbackServer()
        await #expect(throws: SyncthingError.notSyncthing) { try await client(server).identify() }
        server.serve(.init(headers: ["X-Syncthing-Id": "ABC", "X-Syncthing-Version": "v2.2.0"]), at: "/rest/noauth/health")
        let identity = try await client(server).identify()
        #expect(identity.deviceID.rawValue == "ABC" && identity.version == "v2.2.0")
        #expect(server.messages.count == 2 && !server.messages.contains { $0.contains("very-secret") })
    }

    @Test func escapesWhatAServerWouldMisread() async throws {
        let server = try await LoopbackServer()
        _ = try? await client(server).lastModifier(folder: "a;b", path: "c+d;e&f=g.txt")
        #expect(server.requests == ["/rest/db/file?file=c%2Bd%3Be%26f%3Dg.txt&folder=a%3Bb"])
    }

    @Test func noticesThatAnotherProgramRefuses() async throws {
        let server = try await LoopbackServer()
        server.serve(.init(status: 403, body: Data("Forbidden".utf8)), at: "/rest/system/status")
        await #expect(throws: SyncthingError.notSyncthing) { try await client(server).status() }
    }
}

@Suite(.enabled(if: Official.binary != nil)) struct ClientDaemonTests {
    /// With a password, Syncthing doesn't say who it is when it refuses a request.
    @Test(arguments: [false, true]) func tellsAWrongKeyFromAnotherProgram(_ hasPassword: Bool) async throws {
        let sandbox = try Sandbox()
        let node = try PlainNode(home: sandbox("home"), hasPassword: hasPassword)
        defer { node.stop() }
        try await node.waitUntilItAnswers()
        let endpoint = try #require(try SyncthingConfigFile(home: node.home).endpoint)

        let stranger = SyncthingClient(endpoint: SyncthingEndpoint(url: endpoint.url, apiKey: "wrong"))
        await #expect(throws: SyncthingError.unauthorized) { try await stranger.status() }
        #expect(try await stranger.identify().version == "v2.2.0")
        // It would look for a folder without a name if the semicolon weren't escaped.
        #expect(try await SyncthingClient(endpoint: endpoint).ignores("a;b").error?.contains("a;b") == true)
    }
}
