import SwiftUI

/// The buttons at the bottom. The primary one stays exactly where it is from step to step and only changes
/// its label, right on the axis where the halves meet.
struct SetupFooter: View {
    var actions: SetupActions

    var body: some View {
        ZStack {
            HStack {
                if let action = actions.leading { quiet(action) }
                Spacer()
                if let action = actions.trailing { quiet(action) }
            }
            Button(action: actions.primary.run) {
                Text(actions.primary.title).contentTransition(.opacity).frame(minWidth: 150)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.extraLarge)
            .keyboardShortcut(.defaultAction)
            .disabled(!actions.primary.isEnabled)
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 26)
        .padding(.top, 12)
    }

    private func quiet(_ action: SetupActions.Action) -> some View {
        Button(action: action.run) { Text(action.title) }
            .buttonStyle(.borderless)
            .controlSize(.large)
            .keyboardShortcut(action.isCancel ? .cancelAction : nil)
            .disabled(!action.isEnabled)
    }
}
