import SwiftUI

/// A menu of common values that also shows a value set elsewhere, instead of pretending it is one of its own.
struct PresetPicker<Value: Hashable & Comparable>: View {
    var title: LocalizedStringKey
    var explanation: LocalizedStringKey?
    @Binding var value: Value
    var presets: [Value]
    var label: (Value) -> String

    init(_ title: LocalizedStringKey, _ explanation: LocalizedStringKey? = nil, value: Binding<Value>, presets: [Value], label: @escaping (Value) -> String) {
        self.title = title
        self.explanation = explanation
        _value = value
        self.presets = presets
        self.label = label
    }

    var body: some View {
        Picker(selection: $value) {
            ForEach(options, id: \.self) { Text(verbatim: label($0)) }
        } label: {
            Text(title)
            if let explanation { Text(explanation) }
        }
    }

    private var options: [Value] { presets.contains(value) ? presets : (presets + [value]).sorted() }
}
