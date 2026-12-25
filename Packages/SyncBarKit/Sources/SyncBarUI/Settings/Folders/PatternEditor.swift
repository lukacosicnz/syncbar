import AppKit
import SwiftUI

/// A plain text editor without the typing help that would ruin a pattern: smart quotes, dashes and
/// corrections. `TextEditor` can't switch those off.
struct PatternEditor: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollablePlainDocumentContentTextView()
        guard let view = scrollView.documentView as? NSTextView else { return scrollView }
        view.delegate = context.coordinator
        view.font = Self.font
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.textContainerInset = NSSize(width: 5, height: 8)
        view.setAccessibilityLabel(String(localized: "Ignore patterns"))
        view.string = text
        Self.dimComments(in: view)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let view = scrollView.documentView as? NSTextView, view.string != text else { return }
        // Goes through the same steps as typing, so that a preset can be undone.
        let all = NSRange(location: 0, length: (view.string as NSString).length)
        guard view.shouldChangeText(in: all, replacementString: text) else { return }
        view.textStorage?.replaceCharacters(in: all, with: text)
        view.didChangeText()
        view.scrollToEndOfDocument(nil)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            PatternEditor.dimComments(in: view)
            if text.wrappedValue != view.string { text.wrappedValue = view.string }
        }
    }

    private static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    private static func dimComments(in view: NSTextView) {
        guard let storage = view.textStorage else { return }
        let string = storage.string as NSString
        storage.beginEditing()
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: .byParagraphs) { line, range, _, _ in
            let isComment = line.map(IgnorePatternText.isComment) ?? false
            storage.setAttributes([.font: font, .foregroundColor: isComment ? NSColor.secondaryLabelColor : .labelColor], range: range)
        }
        storage.endEditing()
    }
}
