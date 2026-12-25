import SwiftUI

/// A text field that saves when the person is done with it: on Return, or when leaving the field. Escape puts
/// the old text back.
struct CommitField: View {
    var title: LocalizedStringKey
    var value: String
    /// The old text is back, whatever was wrong with a new one.
    var revert: () -> Void
    var commit: (String) -> Void

    @State private var text = ""
    @FocusState private var isFocused: Bool

    init(_ title: LocalizedStringKey, value: String, revert: @escaping () -> Void = {}, commit: @escaping (String) -> Void) {
        self.title = title
        self.value = value
        self.revert = revert
        self.commit = commit
        _text = State(initialValue: value)
    }

    var body: some View {
        TextField(title, text: $text)
            .focused($isFocused)
            .onSubmit(save)
            .onChange(of: isFocused) { if !isFocused { save() } }
            .onChange(of: value) { if !isFocused { text = value } }
            .onExitCommand {
                text = value
                isFocused = false
            }
            // Switching panes takes the field away without ending the edit first.
            .onDisappear(perform: save)
    }

    private func save() {
        let new = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // An empty name helps nobody, so clearing the field means "never mind".
        guard !new.isEmpty, new != value else {
            text = value
            revert()
            return
        }
        text = new
        commit(new)
    }
}
