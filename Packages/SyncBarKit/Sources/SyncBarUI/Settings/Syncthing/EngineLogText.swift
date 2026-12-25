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
        guard context.coordinator.shown != lines, let view = scrollView.documentView as? NSTextView else { return }
        // New lines come in at the end. Follow them, unless the person has scrolled up to read something.
        let isAtEnd = context.coordinator.shown == nil || scrollView.contentView.bounds.maxY >= view.frame.maxY - 24
        context.coordinator.shown = lines
        view.textStorage?.setAttributedString(Self.attributed(lines))
        if isAtEnd { view.scrollToEndOfDocument(nil) }
    }

    final class Coordinator { var shown: [EngineLog.Line]? }

    private static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let boldFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)

    private static func attributed(_ lines: [EngineLog.Line]) -> NSAttributedString {
        let characterWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
        let messageColumn = characterWidth * CGFloat(8 + 2 + 7 + 2)
        let paragraph = NSMutableParagraphStyle()
        // Wrapped lines continue under the message, so times and levels stay easy to scan.
        paragraph.headIndent = messageColumn
        paragraph.tabStops = [NSTextTab(textAlignment: .left, location: characterWidth * 10), NSTextTab(textAlignment: .left, location: messageColumn)]
        paragraph.paragraphSpacing = 3

        let result = NSMutableAttributedString()
        var day = ""
        for line in lines {
            let parts = line.time.split(separator: " ")
            if parts.count == 2, parts[0] != day {
                day = String(parts[0])
                result.append(NSAttributedString(string: "\(day)\n", attributes: [.font: boldFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph]))
            }
            result.append(NSAttributedString(string: "\(parts.last.map(String.init) ?? "")\t", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph]))
            result.append(NSAttributedString(string: "\(line.level.label)\t", attributes: [.font: line.level >= .warning ? boldFont : font, .foregroundColor: line.level.color, .paragraphStyle: paragraph]))
            // A line separator keeps a stack trace inside the paragraph and its indent.
            result.append(NSAttributedString(string: line.message.replacing("\n", with: "\u{2028}") + "\n", attributes: [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]))
        }
        return result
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
