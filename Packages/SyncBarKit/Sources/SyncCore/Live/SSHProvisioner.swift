import Foundation
import ServerSetup
import SyncthingKit

/// Sets up servers with the `ssh` that comes with macOS, so existing keys, aliases and agents just work.
public struct SSHProvisioner: ServerProvisioner {
    private let askPassHelper: URL?
    private let pool = RemoteDaemonPool()

    /// - Parameter askPassHelper: the program ssh starts to ask for a password, see `ServerSetup.init`.
    public init(askPassHelper: URL?) { self.askPassHelper = askPassHelper }

    public func hosts() -> [SSHHost] { SSHConfig.hosts() }
    public func setUp(_ request: ServerSetupRequest) -> AsyncThrowingStream<ServerSetupEvent, any Error> { ServerSetup(askPassHelper: askPassHelper).run(request) }
    public func manualCommands(_ request: ServerSetupRequest) -> String { ServerSetup().manualCommands(for: request) }
    public func undoSetUp(of target: SSHTarget, on server: DeviceID, for mac: DeviceID?) -> AsyncThrowingStream<ServerSetupEvent, any Error> {
        ServerSetup(askPassHelper: askPassHelper).remove(mac, from: target, expecting: server)
    }
    public func health(of target: SSHTarget) -> AsyncThrowingStream<ServerHealth, any Error> { HealthProbe().readings(of: target) }
    public func withDaemon<T: Sendable>(on target: SSHTarget, mayAsk: Bool, _ body: @escaping @Sendable (SyncthingClient) async throws -> T) async throws -> T {
        if !mayAsk {
            return try await pool.withClient(for: target, body)
        }
        return try await RemoteDaemon(askPassHelper: askPassHelper).withClient(for: target, mayAsk: mayAsk, body)
    }
    public func closeConnections() async {
        await pool.closeAll()
    }
}
