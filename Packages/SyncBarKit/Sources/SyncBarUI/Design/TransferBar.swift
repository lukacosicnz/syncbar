import AppKit
import SwiftUI

/// A thin progress line in the color of its direction. The system's bar loses its track on a white list.
struct TransferBar: View {
    var fraction: Double
    var color: Color
    var height: CGFloat = 4

    var body: some View {
        Bar(fraction: min(1, max(0, fraction)), color: color).frame(height: height).accessibilityHidden(true)
    }

    private struct Bar: NSViewRepresentable {
        var fraction: Double
        var color: Color

        func makeNSView(context: Context) -> BarView { BarView() }
        func updateNSView(_ view: BarView, context: Context) {
            view.show(fraction, color: color.resolve(in: context.environment).cgColor, track: Color.primary.opacity(0.1).resolve(in: context.environment).cgColor)
        }
    }
}

/// Grows with Core Animation. New numbers arrive every second, so with SwiftUI the window would hardly ever come to rest.
private final class BarView: NSView {
    private let bar = CALayer()
    private var fraction = 0.0

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(bar)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ fraction: Double, color: CGColor, track: CGColor) {
        CATransaction.withoutAnimation {
            layer?.backgroundColor = track
            bar.backgroundColor = color
        }
        guard fraction != self.fraction else { return }
        self.fraction = fraction
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.6)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        // A new row starts out with what it has to show.
        CATransaction.setDisableActions(window == nil || bounds.isEmpty)
        grow()
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.withoutAnimation {
            layer?.cornerRadius = bounds.height / 2
            bar.cornerRadius = bounds.height / 2
            grow()
        }
    }

    private func grow() { bar.frame = CGRect(x: 0, y: 0, width: max(bounds.height, bounds.width * fraction), height: bounds.height) }
}
