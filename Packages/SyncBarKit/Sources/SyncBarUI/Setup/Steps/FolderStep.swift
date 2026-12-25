import SwiftUI
import SyncCore
import SyncthingKit

/// Picks what to sync: a folder from this Mac, one that a server offers, or, for an additional server, the
/// folders that are already there.
struct FolderStep: View {
    var flow: SetupFlow

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var choice: FolderChoice { flow.choice }

    var body: some View {
        ZStack(alignment: .top) {
            if let sharing = flow.sharing {
                ShareFoldersView(sharing: sharing).transition(change)
            } else if let path = choice.path {
                VStack(spacing: 10) {
                    StepHeader(title: Text("Sync “\(choice.name.isEmpty ? (path as NSString).lastPathComponent : choice.name)”"), isCompact: true)
                    StepForm {
                        FolderFields(choice: choice, path: path, servers: flow.model.snapshot.servers, serverDirectory: serverDirectory) { Task { await flow.pickFolder() } }
                    }
                }
                .transition(change)
            } else {
                VStack(spacing: 16) {
                    StepHeader(title: Text("Choose a folder"), message: explanation, isCompact: true)
                    if !choice.offers.isEmpty { OfferedFolders(offers: choice.offers) { choice.accept($0) } }
                    FolderDropZone { choice.choose($0) } onChoose: { Task { await flow.pickFolder() } }
                }
                .transition(change)
            }
        }
        .animation(.smooth(duration: 0.35), value: choice.path == nil)
        .animation(.smooth(duration: 0.35), value: choice.offers.count)
        .task(id: newServer) { if let newServer { await choice.look(on: newServer) } }
    }

    private var change: AnyTransition { reduceMotion ? .opacity : AnyTransition(.blurReplace) }

    private var serverDirectory: String? { newServer == nil ? nil : flow.pairing.result?.baseDirectory }

    /// The server that this window has set up.
    private var newServer: DeviceID? {
        guard let id = flow.pairing.result?.deviceID, flow.model.snapshot.server(id) != nil else { return nil }
        return id
    }

    private var explanation: Text {
        let servers = flow.model.snapshot.servers
        guard servers.count == 1, let server = servers.first else { return Text("It’s copied to your servers, and changes on any side reach the others.") }
        if server.isUntrusted { return Text("\(server.name) gets an encrypted copy that only this Mac can read.") }
        return Text("It’s copied to \(server.name), and changes on either side reach the other.")
    }
}
