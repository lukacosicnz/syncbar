import AppKit
import SwiftUI
import SyncCore

/// Step by step: letting Syncthing read places that macOS protects. No program can grant this for another, so
/// the best an app can do is to make each step short and to notice when it has worked.
struct AccessHelpView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    /// Folders that were blocked at any time while this window was open, so that they can turn green.
    @State private var concerned: [Folder.ID: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Let Syncthing read your folders").font(.title2.weight(.semibold))
                Text("macOS protects places like Documents, Desktop, iCloud Drive and external disks. Syncthing runs on its own, so it needs a permission of its own.")
                    .foregroundStyle(.secondary)
            }
            Step(number: 1, title: "Open Full Disk Access", text: "In System Settings, under Privacy & Security.") {
                Button("Open System Settings…") { Links.open(Links.fullDiskAccess) }
            }
            Step(number: 2, title: "Add Syncthing to the list and turn it on", text: program == nil
                 ? "Click + and choose the syncthing program that runs on this Mac."
                 : "Drag this icon into the list. If it doesn’t accept it, click +, press ⇧⌘G and paste the path.") {
                if let program { ProgramTile(program: program) }
            }
            Step(number: 3, title: "Restart Syncthing", text: "The permission counts from the next start.") {
                HStack(spacing: 10) {
                    Button("Restart Syncthing") { Task { await restart() } }.disabled(model.isRunning(.engine) || !model.snapshot.engine.canStartAndStop)
                    if model.isRunning(.engine) || model.snapshot.engine.phase == .starting { ProgressView().controlSize(.small) }
                }
            }
            if !concerned.isEmpty { result }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(isSolved ? .defaultAction : .cancelAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 30)
        .padding(.top, 34)
        .padding(.bottom, 22)
        .frame(width: 500)
        .onChange(of: blocked, initial: true) { concerned.merge(blocked) { $1 } }
        .failureAlert()
    }

    private var program: URL? { model.snapshot.engine.binary }

    private var blocked: [Folder.ID: String] {
        Dictionary(model.snapshot.problems.compactMap { problem in
            if case .folderFailed(let id, let name, _, .blockedByMacOS) = problem { (id, name) } else { nil }
        }) { $1 }
    }
    private var isSolved: Bool { !concerned.isEmpty && blocked.isEmpty && model.snapshot.engine.isRunning }

    private var result: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(concerned.sorted { $0.value < $1.value }, id: \.key) { id, name in
                let isBlocked = blocked[id] != nil || !model.snapshot.engine.isRunning
                Label {
                    Text(isBlocked ? "“\(name)” can’t be read yet" : "“\(name)” is syncing again")
                } icon: {
                    Image(systemName: isBlocked ? "lock.fill" : "checkmark.circle.fill").foregroundStyle(isBlocked ? AnyShapeStyle(.secondary) : AnyShapeStyle(Palette.good)).contentTransition(.symbolEffect(.replace))
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.05), in: .rect(cornerRadius: 12, style: .continuous))
        .animation(.smooth, value: blocked)
    }

    private func restart() async {
        guard await model.restartEngine() else { return }
        // Syncthing looks at a broken folder again once a minute. That is a long time for someone who is waiting.
        for _ in 0..<40 where !model.snapshot.engine.isRunning { try? await Task.sleep(for: .milliseconds(500)) }
        for id in blocked.keys { await model.rescan(id) }
    }
}

private struct Step<Content: View>: View {
    var number: Int
    var title: LocalizedStringKey
    var text: LocalizedStringKey
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(verbatim: "\(number)").font(.headline).foregroundStyle(Palette.mac).frame(width: 26, height: 26).background(Palette.mac.opacity(0.14), in: .circle).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(text).foregroundStyle(.secondary)
                }
                content
            }
        }
    }
}

/// The program as Finder shows it, to be dragged into the list in System Settings.
private struct ProgramTile: View {
    var program: URL
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: program.path(percentEncoded: false))).resizable().frame(width: 32, height: 32)
                Text(verbatim: program.lastPathComponent).fontWeight(.medium)
                Image(systemName: "hand.draw").foregroundStyle(.secondary).padding(.leading, 6)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .background(.primary.opacity(isHovered ? 0.1 : 0.06), in: .rect(cornerRadius: 10, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.primary.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [4, 3])) }
            .onHover { isHovered = $0 }
            .onDrag { NSItemProvider(object: program as NSURL) }
            .accessibilityLabel("The syncthing program. Drag it into the list in System Settings.")
            CopyButton(title: "Copy Path", text: program.path(percentEncoded: false))
        }
    }
}
