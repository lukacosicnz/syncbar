import SwiftUI

extension View {
    /// Reports an action from this window that didn't work.
    func failureAlert(_ failure: Binding<InlineFailure?>) -> some View {
        alert(failure.wrappedValue?.message ?? "", isPresented: Binding { failure.wrappedValue != nil } set: { if !$0 { failure.wrappedValue = nil } }, presenting: failure.wrappedValue) { _ in
            Button("OK") {}
        } message: { Text($0.suggestion ?? "") }
    }
}
