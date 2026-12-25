import CoreGraphics
import SwiftUI

/// Slow light in the colors of the two sides: blue from the left, orchid from the right, fading out
/// towards the part of the window that is read and typed into.
struct AmbientBackdrop: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20, paused: reduceMotion)) { context in
            MeshGradient(width: 3, height: 3, points: points(at: reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate), colors: colors)
        }
        .overlay { Grain() }
        .accessibilityHidden(true)
    }

    /// Mixed with the window's own color instead of laid over it: nearly transparent colors have so few
    /// levels left that the fade would show as contour lines.
    private var colors: [Color] {
        let strength = colorScheme == .dark ? 1.0 : 0.8
        let window = Color(nsColor: .windowBackgroundColor)
        let mac = { window.mix(with: Palette.mac, by: $0 * strength) }, server = { window.mix(with: Palette.server, by: $0 * strength) }
        return [mac(0.55), mac(0.14), server(0.5),
                mac(0.3), server(0.05), server(0.26),
                window, window, window]
    }

    /// The corners stay put; everything between them drifts on periods of 15 to 30 seconds that never line up.
    private func points(at time: TimeInterval) -> [SIMD2<Float>] {
        func drift(_ period: Double, _ offset: Double, _ amount: Double) -> Float { Float(sin(time * 2 * .pi / period + offset) * amount) }
        return [
            [0, 0], [0.5 + drift(23, 0, 0.12), 0], [1, 0],
            [0, 0.42 + drift(19, 1, 0.1)], [0.5 + drift(29, 2, 0.13), 0.36 + drift(17, 0.5, 0.08)], [1, 0.42 + drift(21, 3, 0.1)],
            [0, 1], [0.5, 1], [1, 1],
        ]
    }
}

/// Fine noise, too faint to see by itself. It breaks up the steps between neighboring shades that such a
/// wide gradient otherwise shows on an 8-bit display.
private struct Grain: View {
    var body: some View {
        if let tile = Self.tile {
            Image(decorative: tile, scale: 2).resizable(resizingMode: .tile).opacity(0.012).allowsHitTesting(false)
        }
    }

    private static let tile: CGImage? = {
        let side = 256
        var generator = SystemRandomNumberGenerator()
        let pixels = (0..<side * side).flatMap { _ -> [UInt8] in
            let value = UInt8.random(in: 0...255, using: &generator)
            return [value, value, value, 255]
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }()
}
