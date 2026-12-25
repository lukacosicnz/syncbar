import Foundation
import SyncthingKit

/// Turns a server into the other end of the sync, over nothing but `ssh`.
///
/// It installs Syncthing unless it's there, keeps it running with whatever the server has for that, and
/// introduces this Mac to it. All of that happens in the account used to log in; root isn't needed.
/// Running it again is safe and quick: it only does what's missing.
public struct ServerSetup: Sendable {
    private let knownRelease: LinuxRelease?
    /// Tests put a stand-in here.
    var ssh: SSHClient

    /// - Parameters:
    ///   - askPassHelper: A program that ssh starts to ask the user something. It gets the question as its
    ///     first argument and prints the answer; `SYNCBAR_ASKPASS` is set in its environment. Without a
    ///     helper, only logins that need no answer work.
    ///   - knownRelease: Skips looking up the current release.
    public init(askPassHelper: URL? = nil, knownRelease: LinuxRelease? = nil) {
        self.knownRelease = knownRelease
        ssh = SSHClient(askPassHelper: askPassHelper)
    }

    /// Sets up the server. The last event is `.completed`; every error is a `ServerSetupError`. To cancel,
    /// stop iterating or cancel the task that does: ssh is terminated, and the server notices.
    public func run(_ request: ServerSetupRequest) -> AsyncThrowingStream<ServerSetupEvent, any Error> {
        events { [self] report throws(ServerSetupError) in
            let target = try request.target.resolved()
            async let route = ssh.route(to: target)
            var conversation = Conversation(target: target, report: report)
            let facts = try await conversation.run(.setUp(request), with: ssh) { await currentRelease() }

            guard let id = facts["device-id"].flatMap({ try? DeviceID(parsing: $0) }) else {
                throw .failed(step: .start, message: "The server didn’t report its device ID.")
            }
            let (tcp, quic) = (facts["tcp"].flatMap { Int($0) }, facts["quic"].flatMap { Int($0) })
            let way = await route
            // The last step isn't over before we know whether this Mac gets through to the server.
            let isBlocked = if let tcp, way.host != nil { await !way.reaches(port: tcp) } else { false }
            if Task.isCancelled { throw .cancelled }
            conversation.finish()
            if let tcp, isBlocked {
                report(.warning(ServerRoute.firewallAdvice(tcp: tcp, quic: quic ?? tcp, firewall: facts["firewall"], isRoot: facts["user"] == "root")))
            }
            report(.completed(ServerSetupResult(
                deviceID: id, name: facts["name"] ?? target.destination, syncthingVersion: facts["version"] ?? "",
                addresses: way.addresses(tcp: tcp, quic: quic), baseDirectory: facts["base"] ?? request.baseDirectory,
                installedSyncthing: facts["installed"] == "yes")))
        }
    }

    /// Undoes exactly what `run` created on the server, by the list it keeps there. Synced files stay, and
    /// so does everything that was there before: another Syncthing, its settings, the user's services.
    ///
    /// The stream has no `.completed`. It passes through the steps backwards, leaving out those with nothing
    /// to undo, and ends normally. If SyncBar never set up anything there, that's a `.warning`.
    public func remove(from target: SSHTarget) -> AsyncThrowingStream<ServerSetupEvent, any Error> {
        remove(nil, from: target)
    }

    /// The same, but considerate of other Macs: if any were set up to use the server too, only this one is
    /// taken off its list and everything else keeps running for them.
    /// - Parameter server: the login may lead to another Syncthing by now, such as after the server was reinstalled
    ///   and set up again. Then this fails and leaves it alone.
    public func remove(_ mac: DeviceID?, from target: SSHTarget, expecting server: DeviceID? = nil) -> AsyncThrowingStream<ServerSetupEvent, any Error> {
        events { [self] report throws(ServerSetupError) in
            var conversation = Conversation(target: try target.resolved(), report: report)
            _ = try await conversation.run(.remove(mac, expecting: server), with: ssh) { .bundled }
            conversation.finish()
        }
    }

    /// What `run` does, as text to paste into a terminal. It prints the server's device ID at the end.
    public func manualCommands(for request: ServerSetupRequest) -> String {
        var address = "-- " + request.target.destination.shellQuoted
        if let target = try? request.target.resolved() {
            // Quotes look odd around an ordinary name, so there are only any if they're needed.
            let isPlain = target.destination.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "@._-:".contains($0)) }
            address = (target.port.map { "-p \($0) " } ?? "") + (isPlain ? target.destination : target.destination.shellQuoted)
        }
        return """
            ssh \(address) 'sh -s' <<'SYNCBAR'
            # Sets up Syncthing on this server, for the account you log in with. It never deletes files you sync,
            # and running it again does no harm. Paste all of this into Terminal, down to the line that says SYNCBAR.
            # Already logged in to the server? Then replace the first line with: sh <<'SYNCBAR'

            \(RemoteScript(action: .setUp(request), release: knownRelease ?? .bundled).text)SYNCBAR

            """
    }

    private func currentRelease() async -> LinuxRelease {
        if let knownRelease { return knownRelease }
        return (try? await LinuxRelease.latest()) ?? .bundled
    }

    private typealias Report = @Sendable (ServerSetupEvent) -> Void

    private func events(_ work: @escaping @Sendable (@escaping Report) async throws(ServerSetupError) -> Void)
        -> AsyncThrowingStream<ServerSetupEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do throws(ServerSetupError) {
                    try await work { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
