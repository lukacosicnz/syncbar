import AppKit
import SyncCore

/// The mark as an 18-point template image, so macOS tints it to suit the menu bar.
enum MenuBarIcon {
    enum Glyph: Hashable {
        case inSync
        /// Fill level in steps; finer changes wouldn't be visible at this size.
        case working(level: Int)
        case paused, serverMissing, off, alert
        static let levels = 12
    }

    static func glyph(for snapshot: SyncSnapshot) -> Glyph {
        // A problem stays visible even while other folders keep syncing.
        if snapshot.importantProblems.contains(where: { $0.severity == .critical }), snapshot.pause == nil { return .alert }
        return switch snapshot.status {
        case .upToDate, .scanning, .checking: .inSync
        case .syncing: .working(level: Int(((snapshot.transfer.progress ?? 0.5) * Double(Glyph.levels)).rounded(.down)))
        case .connecting, .starting, .stopping: .serverMissing
        case .paused: .paused
        case .macOffline, .serverOffline, .waitingForApproval, .setUp(.server), .setUp(.folder): .serverMissing
        case .stopped, .setUp(.engine): .off
        case .attention, .engineFailed: .alert
        }
    }

    /// What stands next to the mark while files are moving.
    enum Text: Hashable {
        case speeds(download: String, upload: String)
        case progress(String)
    }

    static func text(for snapshot: SyncSnapshot, _ settings: AppSettings) -> Text? {
        guard snapshot.status == .syncing else { return nil }
        switch settings.menuBarStyle {
        case .icon: return nil
        case .iconAndSpeed:
            return .speeds(download: Format.rate(snapshot.transfer.downloadRate, inBits: settings.showsSpeedInBits), upload: Format.rate(snapshot.transfer.uploadRate, inBits: settings.showsSpeedInBits))
        case .iconAndProgress: return snapshot.transfer.progress.map { .progress("\(min(99, Int($0 * 100)))%") }
        }
    }

    /// The mark with text beside it, as a single template image: the menu bar tints it like any other icon, and
    /// two lines of text fit where a button title has room for one.
    static func image(_ glyph: Glyph, text: Text?) -> NSImage {
        guard let text else { return image(glyph) }
        let height: CGFloat = 22, mark = image(glyph)
        let label = Label(text)
        let image = NSImage(size: NSSize(width: 18 + 4 + label.width, height: height), flipped: true) { _ in
            mark.draw(in: NSRect(x: 0, y: (height - 18) / 2, width: 18, height: 18))
            label.draw(at: 22, height: height)
            return true
        }
        image.isTemplate = true
        return image
    }

    private struct Label {
        var lines: [(symbol: String, value: String)]
        var font: NSFont
        var width: CGFloat
        private var symbolWidth: CGFloat = 0

        init(_ text: Text) {
            switch text {
            case .progress(let value):
                lines = [("", value)]
                font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
                // Room for two digits, so that the icons next to this one don't move at 10 %.
                width = max(Self.measure(value, font), Self.measure("88%", font))
            case .speeds(let download, let upload):
                lines = [("↑", upload), ("↓", download)]
                font = .monospacedDigitSystemFont(ofSize: 9, weight: .semibold)
                symbolWidth = 10
                width = symbolWidth + max(Self.measure(download, font), Self.measure(upload, font), Self.measure("88.8 MB/s", font))
            }
        }

        func draw(at x: CGFloat, height: CGFloat) {
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
            let lineHeight = lines.count > 1 ? 10 : ceil(font.ascender - font.descender)
            var y = ((height - lineHeight * CGFloat(lines.count)) / 2).rounded()
            for line in lines {
                (line.symbol as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: attributes)
                let value = Self.measure(line.value, font)
                (line.value as NSString).draw(at: NSPoint(x: symbolWidth > 0 ? x + width - value : x, y: y), withAttributes: attributes)
                y += lineHeight
            }
        }

        private static func measure(_ text: String, _ font: NSFont) -> CGFloat { ceil((text as NSString).size(withAttributes: [.font: font]).width) }
    }

    static func image(_ glyph: Glyph) -> NSImage {
        if let cached = cache[glyph] { return cached }
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            draw(glyph, in: bounds.insetBy(dx: 1.75, dy: 1.75), context)
            return true
        }
        image.isTemplate = true
        cache[glyph] = image
        return image
    }

    private static var cache: [Glyph: NSImage] = [:]

    private static func draw(_ glyph: Glyph, in rect: CGRect, _ context: CGContext) {
        let line: CGFloat = 1.35
        func half(_ side: TwinGeometry.Side, inset: CGFloat = 0) -> CGPath {
            TwinGeometry.half(side, in: rect.insetBy(dx: inset, dy: inset), gap: 1.9 + inset * 2, cornerRadius: 0.8)
        }
        func fill(_ path: CGPath) {
            context.setFillColor(gray: 0, alpha: 1)
            context.addPath(path)
            context.fillPath()
        }
        func outline(_ side: TwinGeometry.Side) {
            context.setStrokeColor(gray: 0, alpha: 1)
            context.setLineWidth(line)
            context.addPath(half(side, inset: line / 2))
            context.strokePath()
        }

        switch glyph {
        case .inSync:
            fill(half(.mac))
            fill(half(.server))
        case .working(let level):
            outline(.mac)
            outline(.server)
            // Never quite empty, which means that Syncthing is off, and never quite full.
            let height = rect.height * CGFloat(min(Glyph.levels - 2, max(3, level))) / CGFloat(Glyph.levels)
            context.saveGState()
            context.clip(to: CGRect(x: rect.minX, y: rect.maxY - height, width: rect.width, height: height))
            fill(half(.mac))
            fill(half(.server))
            context.restoreGState()
        case .paused:
            fill(TwinGeometry.bar(.mac, in: rect))
            fill(TwinGeometry.bar(.server, in: rect))
        case .serverMissing:
            fill(half(.mac))
            outline(.server)
        case .off:
            outline(.mac)
            outline(.server)
        case .alert:
            fill(half(.mac))
            fill(TwinGeometry.exclamation(in: rect))
        }
    }
}
