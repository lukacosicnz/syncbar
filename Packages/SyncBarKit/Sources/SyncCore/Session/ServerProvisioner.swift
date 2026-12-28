import Foundation
import ServerSetup
import SyncthingKit

/// Installs and pairs Syncthing on a server. Behind a protocol so tests can pretend.
public protocol ServerProvisioner: Sendable {
    func hosts() async -> [SSHHost]
    func setUp(_ request: ServerSetupRequest) async -> AsyncThrowingStream<ServerSetupEvent, any Error>
    func manualCommands(_ request: ServerSetupRequest) async -> String
    /// Removes what `setUp` created on the server. Synced files stay.
    /// - Parameter server: the login may lead to another Syncthing by now. Then nothing is removed.
    func undoSetUp(of target: SSHTarget, on server: DeviceID, for mac: DeviceID?) async -> AsyncThrowingStream<ServerSetupEvent, any Error>
    /// How busy the server is, every few seconds for as long as somebody listens. Never asks for a password.
    func health(of target: SSHTarget) -> AsyncThrowingStream<ServerHealth, any Error>
    /// Runs `body` with the server's own Syncthing, reached through a temporary SSH tunnel.
    /// - Parameter mayAsk: whether ssh may ask for a password. If not, it fails right away instead.
    func withDaemon<T: Sendable>(on target: SSHTarget, mayAsk: Bool, _ body: @escaping @Sendable (SyncthingClient) async throws -> T) async throws -> T
    /// Closes any idle pooled SSH tunnels immediately.
    func closeConnections() async
}

public extension ServerProvisioner {
    func closeConnections() async {}
}
