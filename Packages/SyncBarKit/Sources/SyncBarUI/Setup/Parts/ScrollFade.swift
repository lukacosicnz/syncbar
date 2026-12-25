import SwiftUI

extension View {
    /// Fades out the lower edge of a scroll view as long as there is more below. The buttons underneath stay
    /// where they are, so a hard cut would look like a mistake.
    func fadesWhereItContinues() -> some View { modifier(ScrollFade()) }
}

private struct ScrollFade: ViewModifier {
    @State private var continues = false

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Bool.self) { $0.visibleRect.maxY < $0.contentSize.height - 1 } action: { continues = $1 }
            .mask {
                VStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .black.opacity(continues ? 0 : 1)], startPoint: .top, endPoint: .bottom).frame(height: 30)
                }
                .animation(.smooth(duration: 0.2), value: continues)
            }
    }
}
