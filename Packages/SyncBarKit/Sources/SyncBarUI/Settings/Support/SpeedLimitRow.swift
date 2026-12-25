import SwiftUI
import SyncCore

/// The unit people type speeds in. Syncthing stores KiB/s, which nobody thinks in.
nonisolated struct SpeedUnit: Equatable {
    var isBits: Bool

    var symbol: String { isBits ? "Mbit/s" : "MB/s" }
    private var bytesPerUnit: Double { isBits ? 125_000 : 1_000_000 }

    func value(kibibytes: Int) -> Double { Double(kibibytes) * 1024 / bytesPerUnit }
    /// Never zero, because Syncthing reads that as "no limit".
    func kibibytes(_ value: Double) -> Int { max(1, Int(min(value * bytesPerUnit / 1024, 1e9).rounded())) }
}

/// A speed limit: a switch and, while it is on, the value.
struct SpeedLimitRow: View {
    var title: LocalizedStringKey
    /// KiB/s, 0 = unlimited.
    @Binding var limit: Int
    /// Offered when the limit is first switched on, in KiB/s.
    var suggestion: Int

    @Environment(AppModel.self) private var model
    @State private var lastLimit: Int?
    @FocusState private var isFocused: Bool

    var body: some View {
        LabeledContent(title) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if limit > 0 {
                    // Switching the limit off takes the field away, which mustn't switch it on again. What was typed
                    // counts when somebody does.
                    SpeedField(title: title, value: unit.value(kibibytes: limit), isFocused: $isFocused) {
                        if limit > 0 { limit = unit.kibibytes($0) } else { lastLimit = unit.kibibytes($0) }
                    }
                    Text(verbatim: unit.symbol).foregroundStyle(.secondary).padding(.trailing, 4)
                }
                Toggle(title, isOn: isLimited).labelsHidden().toggleStyle(.switch).controlSize(.mini)
                    // In a form, a switch with a hidden label doesn't offer VoiceOver any way to press it.
                    .accessibilityAction { isLimited.wrappedValue.toggle() }
                    // Centred on the capitals next to it, where a form puts its own switches.
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
            }
        }
        .animation(.smooth(duration: 0.2), value: limit > 0)
    }

    private var unit: SpeedUnit { SpeedUnit(isBits: model.settings.showsSpeedInBits) }

    private var isLimited: Binding<Bool> {
        Binding { limit > 0 } set: { isOn in
            if isOn {
                limit = lastLimit ?? suggestion
                isFocused = true
            } else {
                lastLimit = limit
                limit = 0
            }
        }
    }
}

/// Saves the way `CommitField` does: on Return, when leaving the field, and when its page or window goes away.
private struct SpeedField: View {
    var title: LocalizedStringKey
    var value: Double
    var isFocused: FocusState<Bool>.Binding
    var commit: (Double) -> Void

    @State private var text = ""
    private static let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))

    var body: some View {
        TextField(title, text: $text)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
            .frame(width: 64)
            .focused(isFocused)
            .onAppear { text = shown }
            .onSubmit(save)
            .onChange(of: isFocused.wrappedValue) { if !isFocused.wrappedValue { save() } }
            .onChange(of: value) { if !isFocused.wrappedValue { text = shown } }
            .onExitCommand {
                text = shown
                isFocused.wrappedValue = false
            }
            .onDisappear(perform: save)
    }

    private var shown: String { value.formatted(Self.format) }

    private func save() {
        // The field shows two decimals. Leaving it untouched mustn't round what is stored.
        guard text != shown, let new = try? Double(text, format: Self.format), new > 0 else {
            text = shown
            return
        }
        text = new.formatted(Self.format)
        commit(new)
    }
}
