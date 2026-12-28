import Foundation
import ServerSetup

enum GitDiscovery {
    /// Candidates only. Check Syncthing's index on both devices and run the normal Git preflight
    /// before enabling anything. The empty path identifies a checkout at the share root.
    static func paths(root: String, target: SSHTarget?,
                      run: GitHandoffPeer.Runner = GitHandoffTransport.run) async throws -> [String] {
        guard let script = Bundle.module.url(forResource: "GitDiscovery", withExtension: "py"),
              let source = try? String(contentsOf: script, encoding: .utf8) else {
            throw ActionError("Git discovery is missing from this copy of SyncBar.")
        }
        let data = try await run(source, JSONEncoder().encode(["root": root]), target, .seconds(120))
        guard let paths = try? JSONDecoder().decode([String].self, from: data) else {
            let device = target == nil ? "this Mac" : "the server"
            throw ActionError("Couldn’t scan for Git repositories on \(device). Check the shared folder’s path and permissions.")
        }
        return paths
    }
}
