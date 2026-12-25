import Foundation
import SyncthingKit

/// A folder that this app shared between two servers: `on` now shares it with `with`.
struct DirectShare: Hashable, Codable, Sendable {
    var folder: String
    var on: DeviceID
    var with: DeviceID

    var reversed: DirectShare { DirectShare(folder: folder, on: with, with: on) }
}

extension SyncthingClient {
    /// Drops the connections with a device and makes new ones right away, instead of at the next interval.
    ///
    /// This also has to follow every new encryption password. Syncthing keeps several connections with a device and
    /// tells only the first one about it. Files are requested through the others, which answer "no such file" until
    /// they happen to end, maybe days later. (Seen with v2.2.0, where `sendClusterConfig` does that.)
    func redial(_ id: DeviceID) async throws {
        // On its own, because a device would stay paused if this were canceled halfway.
        try await Task {
            try await pause(id)
            do { try await resume(id) } catch {
                try await Task.sleep(for: .seconds(1))
                try await resume(id)
            }
        }.value
    }
}

/// Makes a server sync folders directly with another server.
///
/// Syncthing's "introducer" feature does this by itself as long as everyone is trusted. It can't when one side
/// must only get encrypted data, because the password is never passed on. This fills that gap by editing the
/// trusted server's configuration through its own API.
struct MeshBuilder: Sendable {
    /// The server that is being told about another one.
    struct Host: Sendable, Equatable {
        var id: DeviceID
        var name: String
        var isUntrusted: Bool
    }
    struct Peer: Sendable, Equatable {
        var id: DeviceID
        var name: String
        var addresses: [String]
        var isUntrusted: Bool
    }
    struct Share: Sendable, Equatable {
        var folder: String
        var name: String
        /// The folder's encryption password, if this Mac has one.
        var password: String?
    }

    var host: Host
    var peer: Peer

    /// Only a trusted host encrypts. An untrusted one has nothing but encrypted data to pass on anyway.
    private var encrypts: Bool { peer.isUntrusted && !host.isUntrusted }

    /// The shares that still have to be made on the host.
    func missing(in configuration: Configuration, _ shares: [Share]) -> [Share] {
        shares.filter { share in
            guard let folder = configuration.folders.first(where: { $0.id == share.folder }),
                  let member = folder.devices.first(where: { $0.deviceID == peer.id }) else { return true }
            return encrypts && folder.type != Folder.Direction.receiveEncrypted.rawValue && member.encryptionPassword != share.password
        }
    }

    /// Leaves out shares whose folder hasn't arrived on the host yet.
    ///
    /// `willShare` is called right before a share is made. Whoever keeps track of them must know about it even if
    /// the answer never arrives: a forgotten share would go on sending files after the user has stopped it.
    func connect(_ client: SyncthingClient, sharing shares: [Share], willShare: @Sendable (Share) async -> Void) async throws {
        try await checkIdentity(client)
        let configuration = try await client.configuration()
        let known = configuration.devices.first { $0.deviceID == peer.id }
        if known == nil {
            var body = (try? await client.deviceDefaults())?.objectValue ?? [:]
            body["deviceID"] = .string(peer.id.rawValue)
            body["name"] = .string(peer.name)
            body["addresses"] = .array(peer.addresses.map(JSONValue.string))
            body["untrusted"] = .bool(encrypts)
            body["compression"] = "always"
            // Otherwise it would take back what it's told to stop syncing.
            body["autoAcceptFolders"] = false
            try await client.putDevice(peer.id, .object(body))
        }

        var isPasswordNew = false
        for share in missing(in: configuration, shares) {
            guard let folder = configuration.folders.first(where: { $0.id == share.folder }) else { continue }
            if encrypts, share.password?.isEmpty ?? true { throw ActionError("“\(share.name)” has no encryption password yet. Share it with \(peer.name) on this Mac first.") }
            var member = folder.devices.first { $0.deviceID == peer.id } ?? FolderConfiguration.Member(deviceID: peer.id)
            if encrypts, let password = share.password {
                member.encryptionPassword = password
                isPasswordNew = true
            }
            let members = folder.devices.filter { $0.deviceID != peer.id } + [member]
            await willShare(share)
            try await client.patchFolder(folder.id, ["devices": .array(members.map(\.json))])
        }

        // Marking a device as untrusted makes Syncthing drop every share without a password. Do that only when
        // there is none, so nothing the owner set up on that server is lost.
        if encrypts, let known, !known.untrusted {
            let now = try await client.configuration()
            let hasPlainShare = now.folders.contains { $0.devices.contains { $0.deviceID == peer.id && $0.encryptionPassword.isEmpty } }
            if !hasPlainShare { try await client.patchDevice(peer.id, ["untrusted": true]) }
        }
        if isPasswordNew, let known, !known.paused { try await client.redial(peer.id) }
    }

    /// Stops the host from syncing `folders` with the peer. Of the peer, only the ID has to be known.
    /// - Parameter forGood: the peer goes on offering them, so the host mustn't accept anything from it by itself.
    func disconnect(_ client: SyncthingClient, folders: Set<String>, forGood: Bool = false) async throws {
        try await checkIdentity(client)
        let accepts = try await client.configuration().devices.contains { $0.deviceID == peer.id && $0.autoAcceptFolders }
        if accepts, forGood { try await client.patchDevice(peer.id, ["autoAcceptFolders": false]) }
        // An offer that the peer made just before it was told to stop may still arrive, and such a host takes it.
        for delay in accepts ? [0, 1, 2] : [0] {
            if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
            for folder in try await client.configuration().folders where folders.contains(folder.id) && folder.devices.contains(where: { $0.deviceID == peer.id }) {
                try await client.patchFolder(folder.id, ["devices": .array(folder.devices.filter { $0.deviceID != peer.id }.map(\.json))])
            }
        }
    }

    /// The login may lead to another machine than the one this Mac syncs with, or to another Syncthing on it.
    private func checkIdentity(_ client: SyncthingClient) async throws {
        guard try await client.status().myID == host.id else { throw ActionError("The Syncthing running there isn’t “\(host.name)”. Check the address you log in to.") }
    }
}
