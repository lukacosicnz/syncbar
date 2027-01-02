import Foundation
import Testing
@testable import ServerSetup

/// The messages are what OpenSSH 10.5 on macOS 27 really prints.
@Suite struct SSHFailureTests {
    private static let target = SSHTarget(destination: "root@example.com")

    @Test(arguments: [
        ("ssh: Could not resolve hostname no-such-host.invalid: nodename nor servname provided, or not known", .hostNotFound("no-such-host.invalid")),
        ("hostname contains invalid characters", .hostNotFound("root@example.com")),
        ("ssh: connect to host 127.0.0.1 port 1: Connection refused", .unreachable("Nothing answers SSH connections at this address and port.")),
        ("ssh: connect to host 192.0.2.1 port 22: Operation timed out", .unreachable("It didn’t answer in time.")),
        ("Connection timed out during banner exchange", .unreachable("It didn’t answer in time.")),
        ("Timeout, server example.com not responding.", .unreachable("It didn’t answer in time.")),
        ("ssh: connect to host 192.168.1.7 port 22: No route to host", .unreachable("There’s no connection to its network.")),
        ("ssh: connect to host example.com port 22: Network is unreachable", .unreachable("There’s no connection to its network.")),
        // A firewall, not the login.
        ("ssh: connect to host example.com port 22: Permission denied", .unreachable("connect to host example.com port 22: Permission denied")),
        ("agent@example.com: Permission denied (publickey).", .loginFailed),
        ("Received disconnect from 203.0.113.5 port 22:2: Too many authentication failures", .loginFailed),
        ("Host key verification failed.", .hostKeyRejected),
        ("Connection closed by 203.0.113.5 port 22", .unreachable("It ended the connection before the login was complete. That happens if logging in takes too long, or after too many attempts.")),
        ("kex_exchange_identification: read: Connection reset by peer", .unreachable("It ended the connection before the login was complete. That happens if logging in takes too long, or after too many attempts.")),
    ] as [(String, ServerSetupError)])
    func understandsMessages(_ message: String, _ error: ServerSetupError) {
        #expect(SSHFailure.error(from: ["** WARNING: connection is not using a post-quantum key exchange algorithm.", message], target: Self.target) == error)
    }

    @Test func tellsALostServerFromOneThatNeedsAttention() {
        for error in [.hostNotFound("box"), .unreachable("It didn’t answer in time."), .connectionLost, .cancelled,
                      .failed(step: .start, message: "Syncthing isn’t running on the server.")] as [ServerSetupError] {
            #expect(error.isConnectionLoss)
        }
        for error in [.loginFailed, .hostKeyChanged, .hostKeyRejected, .failed(step: .connect, message: "The server doesn’t allow tunnels."),
                      .failed(step: .configure, message: "The settings can’t be read.")] as [ServerSetupError] {
            #expect(!error.isConnectionLoss)
        }
    }

    @Test func tellsAChangedKeyFromAnUnknownOne() {
        let messages = """
            @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
            @    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @
            @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
            IT IS POSSIBLE THAT SOMEONE IS DOING SOMETHING NASTY!
            Host key for example.com has changed and you have requested strict checking.
            Host key verification failed.
            """
        #expect(SSHFailure.error(from: messages.components(separatedBy: "\n"), target: Self.target) == .hostKeyChanged)
    }

    @Test func aBrokenJumpHostIsAboutTheJumpHost() {
        #expect(SSHFailure.error(from: ["ssh: Could not resolve hostname jump.invalid: nodename nor servname provided, or not known",
                                        "Connection closed by UNKNOWN port 65535"], target: Self.target) == .hostNotFound("jump.invalid"))
        #expect(SSHFailure.error(from: ["Connection closed by UNKNOWN port 65535"], target: Self.target)
            == .unreachable("The jump host or proxy from your ssh configuration doesn’t connect to it."))
    }

    @Test func passesOnWhatItDoesNotKnow() {
        #expect(SSHFailure.error(from: ["/Users/x/.ssh/config: line 2: Bad configuration option: frobnicate", "terminating, 1 bad configuration options"], target: Self.target)
            == .failed(step: .connect, message: "There’s a mistake in your ssh configuration: /Users/x/.ssh/config: line 2: Bad configuration option: frobnicate"))
        #expect(SSHFailure.error(from: ["something new"], target: Self.target) == .failed(step: .connect, message: "ssh says: something new"))
        #expect(SSHFailure.error(from: [], target: Self.target) == .failed(step: .connect, message: "ssh ended without giving a reason."))
    }

    @Test func explainsALoginWithoutAShell() {
        #expect(SSHFailure.error(status: 1, messages: [], answer: "This account is currently not available.", target: Self.target)
            == .failed(step: .connect, message: "The login worked, but the server doesn’t let this account run commands. It says: This account is currently not available."))
        #expect(SSHFailure.error(status: 1, messages: ["'sh' is not recognized as an internal or external command,"], answer: nil, target: Self.target) == .unsupportedSystem("Windows"))
    }

    @Test(arguments: [
        ServerSetupError.hostNotFound("x"), .unreachable("x"), .loginFailed, .hostKeyChanged, .hostKeyRejected, .unsupportedSystem("x"), .missingTool("x"),
        .downloadFailed("x"), .checksumMismatch, .notEnoughSpace, .serviceFailed("x"), .cancelled, .failed(step: .pair, message: "x"),
    ])
    func everyErrorReadsWell(_ error: ServerSetupError) throws {
        let texts = [try #require(error.errorDescription)] + [error.recoverySuggestion].compactMap { $0 }
        for text in texts {
            #expect(!text.contains("'"), "Typographic apostrophes, please: \(text)")
            #expect(text.first?.isUppercase == true || text == "x")
        }
        #expect(error.localizedDescription == error.errorDescription)
    }
}
