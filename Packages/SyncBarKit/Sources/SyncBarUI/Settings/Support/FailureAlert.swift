import AppKit
import SwiftUI
import SyncCore

extension View {
    /// Shows an action that failed, if this is the window someone is working in. Otherwise the menu bar panel has it.
    /// - Parameter isActive: false while a sheet is open. The sheet shows it instead, because it is in front.
    func failureAlert(isActive: Bool = true) -> some View { modifier(FailureAlert(isActive: isActive)) }
}

private struct FailureAlert: ViewModifier {
    var isActive: Bool
    @Environment(AppModel.self) private var model
    @State private var window = WindowReference()
    @State private var failure: AppModel.ActionFailure?

    func body(content: Content) -> some View {
        content
            .background { WindowReader(reference: window).frame(width: 0, height: 0).accessibilityHidden(true) }
            .onChange(of: model.failure?.id, take)
            .alert(failure?.title ?? "", isPresented: Binding { failure != nil } set: { if !$0 { failure = nil } }, presenting: failure) { _ in
                Button("OK", role: .cancel) {}
            } message: {
                Text($0.message)
            }
    }

    /// Takes it out of the model, so that nothing else shows it as well.
    private func take() {
        guard isActive, let new = model.failure, isInFront else { return }
        failure = new
        model.failure = nil
    }

    /// Also when the app isn't active: whoever waits for something switches to another one meanwhile.
    private var isInFront: Bool {
        guard let window = window.window, !PanelController.isShowing else { return false }
        let front = NSApp.mainWindow ?? NSApp.orderedWindows.first { $0.isVisible && !$0.isSheet }
        return front === (window.sheetParent ?? window)
    }
}

private final class WindowReference {
    weak var window: NSWindow?
}

private struct WindowReader: NSViewRepresentable {
    var reference: WindowReference

    func makeNSView(context: Context) -> Reader { Reader() }
    func updateNSView(_ view: Reader, context: Context) { view.reference = reference }

    final class Reader: NSView {
        var reference: WindowReference? { didSet { reference?.window = window } }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reference?.window = window
        }
    }
}
