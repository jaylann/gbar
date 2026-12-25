import AppKit
import SwiftUI

extension View {
    /// Run `action` when the window this view sits in is about to close. `onDisappear` doesn't cover
    /// that: the contents of a closed `Window` scene can stay alive until it opens again.
    func onWindowClose(perform action: @escaping () -> Void) -> some View {
        background(WindowCloseObserver(action: action))
    }
}

private struct WindowCloseObserver: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context _: Context) -> ObservingView {
        ObservingView()
    }

    func updateNSView(_ view: ObservingView, context _: Context) {
        view.action = action
    }

    final class ObservingView: NSView {
        var action: (() -> Void)?

        /// The window is only known once the view has been put into one.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            guard let window else { return }
            center.addObserver(
                self,
                selector: #selector(windowWillClose),
                name: NSWindow.willCloseNotification,
                object: window
            )
        }

        @objc
        private func windowWillClose() {
            action?()
        }
    }
}
