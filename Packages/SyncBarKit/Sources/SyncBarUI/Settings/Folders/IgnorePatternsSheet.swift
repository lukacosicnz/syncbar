import SwiftUI
import SyncCore

/// Edits which files of a folder aren't synced. Nothing is applied until Save, because half a pattern could
/// match far too much.
struct IgnorePatternsSheet: View {
    var folderID: String

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    /// `nil` until the patterns have been read.
    @State private var saved: String?
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var isSaving = false
    @State private var asksToDiscard = false

    private var hasChanges: Bool { saved.map { $0 != text } ?? false }
    private var automatic: Bool { model.snapshot.gitAutomation[folderID]?.isEnabled == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Ignored files in “\(model.snapshot.folder(folderID)?.name ?? folderID)”").font(.title3.weight(.semibold))
                Text("Files that match a pattern stay where they are and aren’t synced. The server has a list of its own.").foregroundStyle(.secondary)
                if automatic || model.snapshot.gitHandoffs.contains(where: { $0.handoff.folderID == folderID }) {
                    Label(automatic ? "Automatic Git Handoff keeps every .git in this folder excluded, even in skipped repositories."
                                    : "When you save, SyncBar keeps each Git Handoff repository’s .git exclusion ahead of your other patterns.", systemImage: "lock.shield")
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(alignment: .top, spacing: 18) {
                editor
                IgnorePatternHelp(text: $text).frame(width: 236).disabled(saved == nil)
            }
            // As tall as the help next to it, however long its text is in another language.
            .fixedSize(horizontal: false, vertical: true)
            if let saveError {
                Label { Text(verbatim: saveError).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.caution) }
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
            }
            HStack {
                Spacer()
                if isSaving { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { if hasChanges { asksToDiscard = true } else { dismiss() } }.keyboardShortcut(.cancelAction)
                Button("Save") { Task { await save() } }
                    .keyboardShortcut("s")
                    .buttonStyle(.borderedProminent)
                    .disabled(!hasChanges || isSaving)
            }
        }
        .padding(20)
        .frame(width: 680)
        .animation(.smooth(duration: 0.2), value: saveError)
        .task { await load() }
        .onChange(of: text) { saveError = nil }
        .interactiveDismissDisabled(hasChanges)
        .confirmationDialog("Discard your changes?", isPresented: $asksToDiscard) {
            Button("Discard Changes", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        } message: { Text("The patterns you edited haven’t been saved.") }
    }

    @ViewBuilder private var editor: some View {
        Group {
            if saved != nil {
                PatternEditor(text: $text)
            } else if let loadError {
                ContentUnavailableView {
                    Label("Couldn’t Read the Patterns", systemImage: "exclamationmark.triangle")
                } description: { Text(verbatim: loadError) } actions: { Button("Try Again") { Task { await load() } } }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(.rect(cornerRadius: 8, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.separator) }
    }

    private func load() async {
        loadError = nil
        do {
            let current = IgnorePatternText.text(try await model.service.ignorePatterns(folderID))
            (text, saved) = (current, current)
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        do {
            try await model.service.setIgnorePatterns(folderID, IgnorePatternText.patterns(text))
            dismiss()
        } catch {
            saveError = IgnorePatternText.explanation(of: error.localizedDescription)
        }
    }
}

/// Presets to switch on and the few rules worth knowing.
private struct IgnorePatternHelp: View {
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Common files").font(.headline)
                ForEach(IgnorePreset.allCases) { preset in
                    Toggle(isOn: contains(preset)) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: preset.title)
                            Text(verbatim: preset.explanation).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Writing patterns").font(.headline)
                VStack(alignment: .leading, spacing: 5) {
                    example("*.mov", "Every file that ends in .mov")
                    example("/exports", "Only at the top of the folder")
                    example("!final.mov", "An exception: sync it anyway. Goes above the pattern.")
                    example("// text", "A note to yourself")
                }
                .font(.subheadline)
                Button("Learn More") { Links.open(Links.ignorePatternHelp) }.buttonStyle(.link)
            }
        }
    }

    private func example(_ pattern: String, _ meaning: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: pattern).monospaced().frame(width: 70, alignment: .leading)
            Text(meaning).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func contains(_ preset: IgnorePreset) -> Binding<Bool> {
        Binding { IgnorePatternText.contains(preset, in: text) } set: { isOn in
            text = isOn ? IgnorePatternText.adding(preset, to: text) : IgnorePatternText.removing(preset, from: text)
        }
    }
}
