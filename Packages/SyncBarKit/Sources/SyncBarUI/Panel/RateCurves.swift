import AppKit
import SwiftUI
import SyncCore

/// What moves in the chart. New numbers arrive every second, and in between everything slides to the left. Core
/// Animation does that outside of this app, for the same reason as in `LiquidEmblem`.
struct RateCurves: NSViewRepresentable {
    var series: [RateSample]
    var scale: ChartScale
    /// How far the right edge trails real time. Without it, nothing slides.
    var lag: TimeInterval?
    var isVisible = true

    func makeNSView(context: Context) -> RateCurvesView { RateCurvesView() }

    func updateNSView(_ view: RateCurvesView, context: Context) {
        let environment = context.environment
        view.color(download: Palette.download.resolve(in: environment).cgColor, upload: Palette.upload.resolve(in: environment).cgColor,
                   line: Color.primary.opacity(0.2).resolve(in: environment).cgColor)
        view.show(series, scale, lag: lag, isVisible: isVisible)
    }
}

final class RateCurvesView: NSView {
    private struct Band {
        let direction: RateCurve.Direction
        let value: KeyPath<RateSample, Double> & Sendable
        /// The colored area below the line. The gradient stays where it is, its mask moves.
        let area = CAGradientLayer(), shape = CAShapeLayer()
        /// Nothing moving means no line, just the zero line that both directions share. So this ends right before it.
        let side = CALayer(), line = CAShapeLayer()
    }

    private let content = CALayer(), zero = CALayer()
    private let bands = [Band(direction: .up, value: \.download), Band(direction: .down, value: \.upload)]
    private var series: [RateSample] = []
    private var scale = ChartScale([])
    private var lag: TimeInterval?
    private var isVisible = true

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(content)
        // From top to bottom, like the curves.
        content.isGeometryFlipped = true
        content.addSublayer(zero)
        for band in bands {
            band.area.mask = band.shape
            band.area.startPoint = CGPoint(x: 0.5, y: band.direction == .up ? 0 : 1)
            band.area.endPoint = CGPoint(x: 0.5, y: band.direction == .up ? 1 : 0)
            band.side.masksToBounds = true
            band.side.addSublayer(band.line)
            band.line.fillColor = nil
            band.line.lineWidth = 1.75
            band.line.lineCap = .round
            band.line.lineJoin = .round
            content.addSublayer(band.area)
            content.addSublayer(band.side)
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func color(download: CGColor, upload: CGColor, line: CGColor) {
        CATransaction.withoutAnimation {
            zero.backgroundColor = line
            for (band, color) in zip(bands, [download, upload]) {
                band.line.strokeColor = color
                band.area.colors = [0.30, 0.04].map { color.copy(alpha: $0) ?? color }
            }
        }
    }

    func show(_ series: [RateSample], _ scale: ChartScale, lag: TimeInterval?, isVisible: Bool) {
        guard series != self.series || scale != self.scale || lag != self.lag || isVisible != self.isVisible else { return }
        let old = self.scale, wasVisible = self.isVisible
        (self.series, self.scale, self.lag, self.isVisible) = (series, scale, lag, isVisible)
        guard isVisible else {
            stopAnimations()
            return
        }
        draw(from: wasVisible && scale != old && lag != nil && window != nil ? old : nil)
    }

    override func layout() {
        super.layout()
        if isVisible { draw(from: nil) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil || !isVisible {
            stopAnimations()
        } else {
            draw(from: nil)
        }
    }

    private func stopAnimations() {
        for band in bands {
            band.shape.removeAllAnimations()
            band.line.removeAllAnimations()
        }
    }

    /// Puts everything where it belongs right now and lets it slide on from there.
    /// - Parameter old: the scale to come from.
    private func draw(from old: ChartScale?) {
        guard !bounds.isEmpty else { return }
        let now = Date.now, start = CACurrentMediaTime(), edge = lag.map { now.addingTimeInterval(-$0) } ?? series.last?.time ?? now
        CATransaction.begin()
        defer { CATransaction.commit() }
        CATransaction.setDisableActions(old == nil)
        // No timing function: that would apply to the sliding as well, whatever it says itself.
        CATransaction.setAnimationDuration(0.6)

        content.frame = bounds
        let base = bounds.height * scale.baseline
        zero.frame = CGRect(x: 0, y: base - 0.5, width: bounds.width, height: 1)
        for band in bands {
            let points = series.map { RateCurve.Point(age: edge.timeIntervalSince($0.time) / ThroughputChart.window, value: $0[keyPath: band.value]) }
            func curve(_ scale: ChartScale, isClosed: Bool) -> CGPath { RateCurve(points: points, direction: band.direction, scale: scale, isClosed: isClosed).path(in: bounds) }

            band.area.frame = bounds
            band.shape.frame = bounds
            // Its coordinates begin at the top of the chart as well, whichever side it is.
            let side = band.direction == .up ? CGRect(x: 0, y: 0, width: bounds.width, height: max(0, base - 1)) : CGRect(x: 0, y: base + 1, width: bounds.width, height: max(0, bounds.height - base - 1))
            band.side.frame = side
            band.side.bounds = side
            for (layer, isClosed) in [(band.shape, true), (band.line, false)] {
                let path = curve(scale, isClosed: isClosed)
                layer.path = path
                if let old { layer.add(Self.change(from: curve(old, isClosed: isClosed), to: path), forKey: "scale") }
                if lag != nil { layer.add(slide(from: start), forKey: "slide") } else { layer.removeAnimation(forKey: "slide") }
            }
        }
    }

    private static func change(from old: CGPath, to new: CGPath) -> CABasicAnimation {
        let change = CABasicAnimation(keyPath: "path")
        change.fromValue = old
        change.toValue = new
        change.timingFunction = CAMediaTimingFunction(name: .default)
        return change
    }

    /// Goes on for longer than it ever has to: the next numbers begin a new one.
    /// - Parameter start: when it is where the points say. It may take a moment until the first picture of it appears.
    private func slide(from start: CFTimeInterval) -> CABasicAnimation {
        let slide = CABasicAnimation(keyPath: "transform.translation.x")
        slide.beginTime = start
        slide.fromValue = 0
        slide.toValue = -bounds.width
        slide.duration = ThroughputChart.window
        // If none ever come, the old ones stay gone.
        slide.fillMode = .forwards
        slide.isRemovedOnCompletion = false
        slide.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 20)
        return slide
    }
}
