import SwiftUI
import SyncCore

struct FolderAdvancedSection: View {
    var folder: Folder
    @Binding var settings: FolderSettings
    @Environment(AppModel.self) private var model
    @State private var isExpanded = false
    @State private var rejected: FolderPathCheck.Finding?

    var body: some View {
        Section("Advanced", isExpanded: $isExpanded) {
            ExplainedToggle("Watch for changes", "Changes sync within seconds. When this is off, they wait for the next full check.", isOn: $settings.watchesForChanges)
            PresetPicker("Check the whole folder", "Finds changes that were missed, for example while Syncthing wasn’t running.",
                         value: $settings.rescanInterval, presets: [600, 1800, 3600, 6 * 3600, 24 * 3600, 0], label: Self.interval)
            Picker("Sync first", selection: $settings.order) {
                ForEach(FolderSettings.PullOrder.allCases, id: \.self) { Text($0.title) }
            }
            ExplainedToggle("Ignore permissions", "Leaves out who may read, write and run a file. For servers whose disk can’t store that.", isOn: $settings.ignoresPermissions)
            if let percent = Binding($settings.minimumFreeDiskPercent) {
                PresetPicker("Keep free on this disk", "The folder stops syncing when less space than this is left.",
                             value: percent, presets: [0, 1, 2, 5, 10, 20], label: Self.percent)
            }
            LabeledContent {
                Button("Change…", action: changeLocation)
            } label: {
                Text("Location")
                Text("If you moved the folder in Finder, choose where it is now. SyncBar doesn’t move files.")
            }
            LabeledContent("Folder ID") {
                HStack(spacing: 6) {
                    Text(verbatim: folder.id).monospaced().lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    CopyButton(title: "Copy Folder ID", text: folder.id).labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
        }
        .alert(rejected?.title ?? "", isPresented: Binding { rejected != nil } set: { if !$0 { rejected = nil } }, presenting: rejected) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0.message) }
    }

    private static func interval(_ seconds: Int) -> String {
        switch seconds {
        case ...0: "Never"
        case 3600: "Every hour"
        case 86_400: "Every day"
        default: "Every " + Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .wide))
        }
    }
    private static func percent(_ value: Double) -> String {
        value > 0 ? (value / 100).formatted(.percent.precision(.fractionLength(0...1))) : "Nothing"
    }

    private func changeLocation() {
        Task {
            guard let url = await FolderPicker.choose(prompt: "Use This Folder", message: "Choose where “\(folder.name)” is now.", startingAt: folder.path) else { return }
            let path = url.path(percentEncoded: false)
            let findings = FolderPathCheck.evaluate(path, existing: model.snapshot.folders.filter { $0.id != folder.id })
            if findings.isBlocked {
                rejected = findings.telling.first
            } else {
                let id = folder.id
                await model.perform(.folder(id), failureTitle: "Couldn’t change the location") { try await $0.moveFolder(id, to: path) }
            }
        }
    }
}

extension FolderSettings.PullOrder {
    var title: LocalizedStringKey {
        switch self {
        case .random: "In any order"
        case .alphabetic: "By name"
        case .smallestFirst: "Smallest files"
        case .largestFirst: "Largest files"
        case .oldestFirst: "Oldest files"
        case .newestFirst: "Newest files"
        }
    }
}
