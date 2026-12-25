import AppKit
import SwiftUI
import SyncCore

struct EngineLogSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// `nil` until the log has been read.
    @State private var lines: [EngineLog.Line]?
    @State private var level = EngineLog.Level.info
    @State private var query = ""

    private static let lineLimit = 1000

    var body: some View {
        let shown = EngineLog.filtered(lines ?? [], from: level, containing: query)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Syncthing log").font(.title3.weight(.semibold))
                Spacer()
                Picker("Show", selection: $level) {
                    Text("Everything").tag(EngineLog.Level.debug)
                    Text("Information").tag(EngineLog.Level.info)
                    Text("Warnings and errors").tag(EngineLog.Level.warning)
                    Text("Errors").tag(EngineLog.Level.error)
                }
                .labelsHidden()
                .fixedSize()
                TextField("Filter", text: $query, prompt: Text("Filter")).textFieldStyle(.roundedBorder).frame(width: 170)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()
            content(shown).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(nsColor: .textBackgroundColor))
            Divider()

            HStack(spacing: 10) {
                if let file = model.snapshot.engine.logFile {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                }
                CopyButton(title: "Copy", text: shown.map(\.plainText).joined(separator: "\n")).labelStyle(.titleAndIcon).disabled(shown.isEmpty)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(minWidth: 640, idealWidth: 760, minHeight: 420, idealHeight: 500)
        .task {
            // Cheap enough to read again and again: a local file, and only while the sheet is open.
            while !Task.isCancelled {
                let new = EngineLog.parse(await model.service.engineLog(lines: Self.lineLimit))
                if new != lines { lines = new }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    @ViewBuilder private func content(_ shown: [EngineLog.Line]) -> some View {
        if lines == nil {
            ProgressView().controlSize(.small)
        } else if lines?.isEmpty == true {
            ContentUnavailableView("Nothing Logged Yet", systemImage: "text.alignleft", description: Text("Syncthing starts writing when it first runs."))
        } else if shown.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            EngineLogText(lines: shown)
        }
    }
}

private extension EngineLog.Line {
    var plainText: String { time.isEmpty ? message : "\(time) \(level.label) \(message)" }
}
