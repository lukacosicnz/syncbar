import AppKit
import SwiftUI
import SyncCore

struct EngineAdvancedSection: View {
    /// False if that is at the top of the page.
    var offersOwnEngine: Bool
    @Environment(AppModel.self) private var model
    @State private var isExpanded = false
    @State private var confirmation: Confirmation?

    private enum Confirmation { case rebuildIndex, remove }

    var body: some View {
        let engine = model.snapshot.engine
        Section("Advanced", isExpanded: $isExpanded) {
            if offersOwnEngine { OwnEngineRows() }
            if let home = engine.home {
                LabeledContent {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([home]) }
                } label: {
                    Text("Configuration folder")
                    Text(verbatim: (home.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)
                }
            }
            if engine.phase != .notInstalled {
                LabeledContent {
                    Button("Rebuild…") { confirmation = .rebuildIndex }.disabled(!engine.isRunning || engine.management != .standalone || model.isRunning(.other("index")))
                } label: {
                    Text("Rebuild the index")
                    Text("Helps when Syncthing shows files as missing that are there.")
                }
                removal(engine)
            }
        }
        .confirmationDialog(title, isPresented: Binding { confirmation != nil } set: { if !$0 { confirmation = nil } }, presenting: confirmation) { confirmation in
            switch confirmation {
            case .rebuildIndex: Button("Rebuild Index", action: rebuildIndex)
            case .remove: Button("Remove Syncthing", role: .destructive, action: remove)
            }
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            switch confirmation {
            case .rebuildIndex: Text("Syncthing checks every file in every folder again, which can take hours. Your files aren’t changed, and the old index is kept as a backup.")
            case .remove: Text("Syncing stops on this Mac. Your files stay where they are, here and on your servers. Your settings and this Mac’s device ID are kept, so you can set it up again later.")
            }
        }
    }

    private func removal(_ engine: EngineInfo) -> some View {
        LabeledContent {
            Button("Remove…", role: .destructive) { confirmation = .remove }.disabled(engine.management != .standalone || model.isRunning(.engine))
        } label: {
            Text("Remove Syncthing from this Mac")
            switch engine.management {
            case .standalone: Text("Your files and settings stay.")
            case .launchAgent, .external: Text("SyncBar didn’t install this copy. Remove it the way it was installed.")
            }
        }
    }

    private var title: LocalizedStringKey {
        confirmation == .remove ? "Remove Syncthing from this Mac?" : "Rebuild the index?"
    }

    private func rebuildIndex() {
        Task { await model.perform(.other("index"), failureTitle: "Couldn’t rebuild the index") { try await $0.resetIndex() } }
    }
    private func remove() {
        Task { await model.perform(.engine, failureTitle: "Couldn’t remove Syncthing") { try await $0.removeEngine() } }
    }
}
