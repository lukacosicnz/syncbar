import AppKit
import SwiftUI

// The emblem while something is moving. It can be on screen for as long as a big sync takes, so Core Animation moves it:
// that happens outside of this app. SwiftUI would go through the whole window again for every single frame.

/// Progress rises like a liquid in both halves.
struct LiquidEmblem: NSViewRepresentable {
    var level: Double
    @Environment(PanelPresentation.self) private var presentation: PanelPresentation?

    func makeNSView(context: Context) -> LiquidView { LiquidView() }

    func updateNSView(_ view: LiquidView, context: Context) {
        let environment = context.environment
        let isMoving = !environment.accessibilityReduceMotion && presentation?.isShown != false
        view.show(level: level, isMoving: isMoving, mac: Palette.mac.resolve(in: environment).cgColor,
                  server: Palette.server.resolve(in: environment).cgColor, empty: Color.primary.opacity(0.1).resolve(in: environment).cgColor)
    }
}

/// The halves take turns bobbing, as long as the amount of work isn't known.
struct BobbingEmblem: NSViewRepresentable {
    @Environment(PanelPresentation.self) private var presentation: PanelPresentation?

    func makeNSView(context: Context) -> BobbingView { BobbingView() }

    func updateNSView(_ view: BobbingView, context: Context) {
        let environment = context.environment
        let isMoving = !environment.accessibilityReduceMotion && presentation?.isShown != false
        view.show(isMoving: isMoving, mac: Palette.mac.resolve(in: environment).cgColor, server: Palette.server.resolve(in: environment).cgColor)
    }
}

final class LiquidView: NSView {
    private struct Half {
        let side: TwinGeometry.Side
        let glass = CALayer(), outline = CAShapeLayer(), liquid = CAShapeLayer()
    }

    private let halves = [Half(side: .mac), Half(side: .server)]
    private let empty = CAShapeLayer()
    private var level = 0.0
    private var isMoving = false

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(empty)
        for half in halves {
            half.glass.mask = half.outline
            half.glass.addSublayer(half.liquid)
            layer?.addSublayer(half.glass)
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(level: Double, isMoving: Bool, mac: CGColor, server: CGColor, empty: CGColor) {
        CATransaction.withoutAnimation {
            self.empty.fillColor = empty
            halves[0].liquid.fillColor = mac
            halves[1].liquid.fillColor = server
        }
        // Never quite empty or full while work remains, so the state stays recognisable.
        let level = min(0.96, max(0.06, level)), isRise = level != self.level
        self.level = level
        if isMoving != self.isMoving {
            self.isMoving = isMoving
            if !isMoving { for half in halves { half.liquid.removeAnimation(forKey: "flow") } }
            needsLayout = true
        } else if isRise {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.8)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
            fill()
            CATransaction.commit()
        }
        flow()
    }

    override func layout() {
        super.layout()
        CATransaction.withoutAnimation {
            let outlines = CGMutablePath()
            for half in halves {
                let outline = TwinGeometry.half(half.side, in: bounds)
                outlines.addPath(outline)
                half.glass.frame = bounds
                half.outline.frame = bounds
                half.outline.path = outline
                half.liquid.path = surface()
                half.liquid.removeAllAnimations()
            }
            empty.frame = bounds
            empty.path = outlines
            fill()
        }
        flow()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            for half in halves { half.liquid.removeAllAnimations() }
        } else {
            flow()
        }
    }

    private func fill() {
        for half in halves { half.liquid.position = CGPoint(x: 0, y: bounds.height * level) }
    }

    private var wavelength: CGFloat { bounds.width / 1.3 }

    /// Everything below a wave, one wavelength longer than what can be seen of it.
    private func surface() -> CGPath {
        let height = isMoving ? bounds.height * 0.028 : 0, length = bounds.width + wavelength, path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: -bounds.height))
        for step in 0...48 {
            let x = length * CGFloat(step) / 48
            path.addLine(to: CGPoint(x: x, y: sin(x / wavelength * 2 * .pi) * height))
        }
        path.addLine(to: CGPoint(x: length, y: -bounds.height))
        path.closeSubpath()
        return path
    }

    /// Lets the waves pass, unless they already do.
    private func flow() {
        guard isMoving, window != nil, !bounds.isEmpty else { return }
        for half in halves where half.liquid.animation(forKey: "flow") == nil {
            let flow = CABasicAnimation(keyPath: "transform.translation.x")
            flow.fromValue = 0
            flow.toValue = -wavelength
            flow.duration = 2.6
            // Out of step, so they look like two.
            flow.timeOffset = half.side == .mac ? 0 : 0.8
            half.liquid.addForever(flow, key: "flow")
        }
    }
}

final class BobbingView: NSView {
    private let halves = [TwinGeometry.Side.mac: CAShapeLayer(), .server: CAShapeLayer()]
    private var isMoving = false

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        for half in halves.values { layer?.addSublayer(half) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(isMoving: Bool, mac: CGColor, server: CGColor) {
        CATransaction.withoutAnimation {
            halves[.mac]?.fillColor = mac
            halves[.server]?.fillColor = server
        }
        if isMoving != self.isMoving {
            self.isMoving = isMoving
            if !isMoving { for half in halves.values { half.removeAnimation(forKey: "bob") } }
            needsLayout = true
        }
        bob()
    }

    override func layout() {
        super.layout()
        CATransaction.withoutAnimation {
            for (side, half) in halves {
                half.frame = bounds
                // Room to move.
                half.path = TwinGeometry.half(side, in: bounds.insetBy(dx: bounds.width * 0.05, dy: bounds.height * 0.05))
                half.removeAllAnimations()
            }
        }
        bob()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            for half in halves.values { half.removeAllAnimations() }
        } else {
            bob()
        }
    }

    private func bob() {
        guard isMoving, window != nil, !bounds.isEmpty else { return }
        for (side, half) in halves where half.animation(forKey: "bob") == nil {
            let reach = bounds.height * (side == .mac ? 0.054 : -0.054)
            let bob = CABasicAnimation(keyPath: "transform.translation.y")
            bob.fromValue = -reach
            bob.toValue = reach
            bob.duration = 0.98
            bob.autoreverses = true
            bob.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            half.addForever(bob, key: "bob")
        }
    }
}

private extension CALayer {
    func addForever(_ animation: CABasicAnimation, key: String) {
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        // Slow movements look the same with fewer frames.
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
        add(animation, forKey: key)
    }
}

extension CATransaction {
    static func withoutAnimation(_ change: () -> Void) {
        begin()
        setDisableActions(true)
        change()
        commit()
    }
}
