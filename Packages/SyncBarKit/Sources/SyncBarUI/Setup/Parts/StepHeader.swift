import SwiftUI

/// The headline of a step and the sentence that explains it, centered below the mark.
struct StepHeader: View {
    var title: Text
    var message: Text?
    /// Steps with a form keep the sentence smaller, to leave room for the fields.
    var isCompact = false

    @AccessibilityFocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: isCompact ? 4 : 6) {
            title
                .font(.largeTitle.bold())
                .lineLimit(1).minimumScaleFactor(0.6)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($isFocused)
            if let message {
                message
                    .font(isCompact ? .body : .title3)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.center)
        .frame(width: SetupMetrics.contentWidth)
        // VoiceOver would otherwise stay on a button whose meaning has just changed.
        .onAppear { isFocused = true }
    }
}
