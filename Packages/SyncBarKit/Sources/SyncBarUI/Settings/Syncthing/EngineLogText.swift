import AppKit
import SwiftUI

/// The log as one selectable text. `Text` can't scroll thousands of lines smoothly or be searched with ⌘F.
struct EngineLogText: NSViewRepresentable {
    var lines: [EngineLog.Line]

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        guard let view = scrollView.documentView as? NSTextView else { return scrollView }
        view.isEditable = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.drawsBackground = false
        scrollView.drawsBackground = false
        view.textContainerInset = NSSize(width: 8, height: 10)
        view.setAccessibilityLabel(String(localized: "Syncthing log"))
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator, old = coordinator.shown
        guard old != lines, let view = scrollView.documentView as? NSTextView, let storage = view.textStorage else { return }
        // New lines come in at the end. Follow them, unless the person has scrolled up to read something.
        let isAtEnd = old.isEmpty || scrollView.contentView.bounds.maxY >= view.frame.maxY - 24
        let parts = Self.attributed(lines)
        // Mostly some lines are new and as many have gone at the top. The others aren't touched, because replacing them
        // would undo the selection. So would changing both ends in one go.
        if let gone = old.indices.first(where: { old[$0...].elementsEqual(lines.prefix(old.count - $0)) }) {
            // What is the first line now may have to say the day.
            if gone > 0 { storage.replaceCharacters(in: NSRange(location: 0, length: coordinator.lengths[...gone].reduce(0, +)), with: parts[0]) }
            storage.append(Self.joined(parts[(old.count - gone)...]))
        } else {
            storage.setAttributedString(Self.joined(parts[...]))
        }
        (coordinator.shown, coordinator.lengths) = (lines, parts.map(\.length))
        if isAtEnd { view.scrollToEndOfDocument(nil) }
    }

    final class Coordinator {
        var shown: [EngineLog.Line] = []
        /// How long each of these lines is in the text.
        var lengths: [Int] = []
    }

    private static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let boldFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)

    private static func joined(_ parts: ArraySlice<NSAttributedString>) -> NSAttributedString {
        parts.reduce(into: NSMutableAttributedString()) { $0.append($1) }
    }

    /// The text of each line. The first one of a day begins with the date.
    private static func attributed(_ lines: [EngineLog.Line]) -> [NSAttributedString] {
        let characterWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
        let messageColumn = characterWidth * CGFloat(8 + 2 + 7 + 2)
        let paragraph = NSMutableParagraphStyle()
        // Wrapped lines continue under the message, so times and levels stay easy to scan.
        paragraph.headIndent = messageColumn
        paragraph.tabStops = [NSTextTab(textAlignment: .left, location: characterWidth * 10), NSTextTab(textAlignment: .left, location: messageColumn)]
        paragraph.paragraphSpacing = 3

        var day = ""
        return lines.map { line in
            let result = NSMutableAttributedString()
            let parts = line.time.split(separator: " ")
            if parts.count == 2, parts[0] != day {
                day = String(parts[0])
                result.append(NSAttributedString(string: "\(day)\n", attributes: [.font: boldFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph]))
            }
            result.append(NSAttributedString(string: "\(parts.last.map(String.init) ?? "")\t", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph]))
            result.append(NSAttributedString(string: "\(line.level.label)\t", attributes: [.font: line.level >= .warning ? boldFont : font, .foregroundColor: line.level.color, .paragraphStyle: paragraph]))
            // A line separator keeps a stack trace inside the paragraph and its indent.
            result.append(NSAttributedString(string: line.message.replacing("\n", with: "\u{2028}") + "\n", attributes: [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]))
            return result
        }
    }
}

private extension EngineLog.Level {
    var color: NSColor {
        switch self {
        case .debug, .info: .secondaryLabelColor
        case .warning: .systemOrange
        case .error: .systemRed
        }
    }
}
