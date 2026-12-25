import CoreGraphics
import SwiftUI

/// The app's mark: a circle cut in two. The left half is this Mac, the right half the server.
/// The same outlines draw the menu bar icon, the emblem in the panel and the setup window.
nonisolated enum TwinGeometry {
    enum Side { case mac, server }

    /// One half of the circle inscribed in `rect`, with a gap down the middle and softened corners.
    static func half(_ side: Side, in rect: CGRect, gap: CGFloat, cornerRadius r: CGFloat) -> CGPath {
        let radius = min(rect.width, rect.height) / 2
        let center = CGPoint(x: rect.midX, y: rect.midY)
        // Built for the left half; the right half is its mirror image.
        let flat = center.x - gap / 2
        let dx = -(gap / 2 + r)
        let dy = sqrt(max(0, pow(radius - r, 2) - dx * dx))
        let angle = atan2(dy, dx)

        let path = CGMutablePath()
        path.addArc(center: CGPoint(x: flat - r, y: center.y + dy), radius: r, startAngle: 0, endAngle: angle, clockwise: false)
        path.addArc(center: center, radius: radius, startAngle: angle, endAngle: 2 * .pi - angle, clockwise: false)
        path.addArc(center: CGPoint(x: flat - r, y: center.y - dy), radius: r, startAngle: 2 * .pi - angle, endAngle: 2 * .pi, clockwise: false)
        path.closeSubpath()
        guard side == .server else { return path }
        var mirror = CGAffineTransform(translationX: 2 * center.x, y: 0).scaledBy(x: -1, y: 1)
        return path.copy(using: &mirror) ?? path
    }

    /// The same in the proportions of the emblem.
    static func half(_ side: Side, in rect: CGRect) -> CGPath {
        let size = min(rect.width, rect.height)
        return half(side, in: rect, gap: size * 0.1, cornerRadius: size * 0.055)
    }

    /// The halves drawn in to become a pause symbol.
    static func bar(_ side: Side, in rect: CGRect) -> CGPath {
        let size = min(rect.width, rect.height)
        let width = size * 0.27, height = size * 0.8, gap = size * 0.17
        let x = side == .mac ? rect.midX - gap / 2 - width : rect.midX + gap / 2
        return CGPath(roundedRect: CGRect(x: x, y: rect.midY - height / 2, width: width, height: height), cornerWidth: width * 0.36, cornerHeight: width * 0.36, transform: nil)
    }

    /// An exclamation mark standing where the server half would be.
    static func exclamation(in rect: CGRect) -> CGPath {
        let size = min(rect.width, rect.height)
        let width = size * 0.17
        let x = rect.midX + size * 0.16
        let path = CGMutablePath()
        path.addRoundedRect(in: CGRect(x: x, y: rect.midY - size * 0.44, width: width, height: size * 0.57), cornerWidth: width / 2, cornerHeight: width / 2)
        path.addEllipse(in: CGRect(x: x - width * 0.08, y: rect.midY + size * 0.24, width: width * 1.16, height: width * 1.16))
        return path
    }
}

/// SwiftUI face of `TwinGeometry`.
nonisolated struct HalfDisc: Shape {
    var side: TwinGeometry.Side
    func path(in rect: CGRect) -> Path { Path(TwinGeometry.half(side, in: rect)) }
}

nonisolated struct PauseBar: Shape {
    var side: TwinGeometry.Side
    func path(in rect: CGRect) -> Path { Path(TwinGeometry.bar(side, in: rect)) }
}

nonisolated struct ExclamationMark: Shape {
    func path(in rect: CGRect) -> Path { Path(TwinGeometry.exclamation(in: rect)) }
}
