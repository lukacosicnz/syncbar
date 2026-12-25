import AppKit
import SwiftUI

extension View {
    /// A task that rests while the window is in the Dock or hidden. Asking for long lists is work for
    /// Syncthing too, and pointless as long as nobody can see the answer.
    func taskWhileVisible(when active: Bool = true, _ action: @escaping () async -> Void) -> some View {
        modifier(TaskWhileVisible(active: active, action: action))
    }
}

private struct TaskWhileVisible: ViewModifier {
    var active: Bool
    var action: () async -> Void
    @State private var isVisible = true

    func body(content: Content) -> some View {
        content
            .task(id: isVisible && active) { if isVisible && active { await action() } }
            .background { WindowProbe(isVisible: $isVisible).frame(width: 0, height: 0).accessibilityHidden(true) }
    }
}

/// Being covered by other windows doesn't count as hidden: the window can be uncovered at any moment, and
/// should be up to date by then.
private struct WindowProbe: NSViewRepresentable {
    @Binding var isVisible: Bool

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.change = { isVisible = $0 } }

    final class Probe: NSView {
        var change: (Bool) -> Void = { _ in }
        private var observation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observation = window?.observe(\.isVisible) { [weak self] window, _ in
                MainActor.assumeIsolated { self?.change(window.isVisible) }
            }
        }
    }
}
