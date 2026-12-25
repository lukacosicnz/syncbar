import AppKit
import SwiftUI
import SyncCore

struct AboutPane: View {
    var body: some View {
        PaneForm {
            Section {
                VStack(spacing: 12) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high).frame(width: 96, height: 96).accessibilityHidden(true)
                    VStack(spacing: 3) {
                        Text(verbatim: Self.name).font(.largeTitle.weight(.semibold))
                        if let version = Self.version { Text("Version \(version)").foregroundStyle(.secondary).textSelection(.enabled) }
                    }
                    Text("Keeps folders on this Mac in sync with your own server, using Syncthing.")
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            .listRowBackground(Color.clear)

            Section {
                LabeledContent {
                    DiagnosticsButton()
                } label: {
                    Text("Report a problem")
                    Text("Copies the current state and recent log entries. Your API key, addresses and the names of servers and folders are left out. File names can still appear.")
                }
            }

            Section {
                link("Syncthing documentation", Links.syncthingDocumentation)
                link("Syncthing releases", Links.syncthingReleases)
            } footer: {
                Text("Syncthing is a trademark of the Syncthing Foundation. SyncBar is an independent app that uses it.").font(.footnote)
            }
        }
    }

    private func link(_ title: LocalizedStringKey, _ url: URL?) -> some View {
        Button { Links.open(url) } label: {
            HStack {
                Text(title)
                Spacer()
                Image(systemName: "arrow.up.forward").foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isLink)
    }

    private static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "SyncBar"

    private static var version: String? {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return nil }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return build.map { "\(version) (\($0))" } ?? version
    }
}

/// Collects the diagnostics when pressed, so they describe this moment and not the one the pane was opened.
private struct DiagnosticsButton: View {
    @Environment(AppModel.self) private var model
    @State private var isCollecting = false
    @State private var didCopy = false

    var body: some View {
        Button(didCopy ? "Copied" : "Copy Diagnostics", systemImage: didCopy ? "checkmark" : "document.on.document") {
            isCollecting = true
            Task {
                let text = await model.service.diagnostics()
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                isCollecting = false
                didCopy = true
            }
        }
        .contentTransition(.symbolEffect(.replace))
        .disabled(isCollecting)
        .task(id: didCopy) {
            guard didCopy else { return }
            try? await Task.sleep(for: .seconds(1.6))
            didCopy = false
        }
    }
}
