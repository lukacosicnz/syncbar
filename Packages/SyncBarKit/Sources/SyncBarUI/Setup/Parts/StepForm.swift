import SwiftUI

/// The fields of a step, in the compact two-column layout of a Mac dialog. Scrolls if there is more than
/// fits, so the buttons below never move.
struct StepForm<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            Form { content }
                .formStyle(.columns)
                .frame(width: SetupMetrics.formWidth)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .fadesWhereItContinues()
    }
}

/// A line of explanation under the control it belongs to.
struct FieldNote: View {
    var text: Text
    /// Something has to be corrected. The symbol says so too, and the words stay easy to read.
    var isWarning = false

    init(_ text: Text, isWarning: Bool = false) {
        self.text = text
        self.isWarning = isWarning
    }

    var body: some View {
        LabeledContent("") {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if isWarning { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.caution).imageScale(.small).accessibilityLabel("Warning") }
                text.foregroundStyle(isWarning ? .primary : .secondary).fixedSize(horizontal: false, vertical: true)
            }
            .font(.callout)
        }
    }
}

/// Marks a server that only gets encrypted copies.
struct EncryptedLabel: View {
    var body: some View {
        Label("Encrypted", systemImage: "lock.fill").font(.callout).foregroundStyle(.secondary).labelIconToTitleSpacing(4)
    }
}
