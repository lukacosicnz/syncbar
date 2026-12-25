import SwiftUI

/// A thin progress line in the color of its direction. The system's bar loses its track on a white list.
struct TransferBar: View {
    var fraction: Double
    var color: Color
    var height: CGFloat = 4

    var body: some View {
        GeometryReader { proxy in
            Capsule().fill(.primary.opacity(0.1))
            Capsule().fill(color).frame(width: max(height, proxy.size.width * min(1, max(0, fraction))))
        }
        .frame(height: height)
        .animation(.smooth(duration: 0.6), value: fraction)
        .accessibilityHidden(true)
    }
}
