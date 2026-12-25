import SwiftUI

extension Notification.Name {
    /// Posted by `StatusItemController` to ask the SwiftUI side to open the Settings scene.
    static let gbarOpenSettings = Notification.Name("gbar.openSettings")
}

/// gbar — a GitHub companion in the macOS menu bar. `LSUIElement` (set in Info.plist) makes this
/// an agent app: menu-bar only, no dock icon, no main window. The status item and its popover are
/// managed imperatively by `StatusItemController` (see there for why not `MenuBarExtra`).
@main
struct GbarApp: App {
    @NSApplicationDelegateAdaptor(StatusItemController.self) private var appDelegate

    var body: some Scene {
        // A permanently-hidden window that keeps a view in the scene graph so
        // `@Environment(\.openWindow)` resolves — the only reliable way to open the Settings
        // window from our AppKit status item. Must be declared *before* the Settings window.
        Window("", id: "gbar.settingsOpener") {
            SettingsOpener()
        }
        .windowResizability(.contentSize)
        .defaultSize(SettingsOpener.size)

        // A plain `Window` (not a `Settings` scene) so `.hiddenTitleBar` applies: it drops the
        // vibrancy titlebar material that a `Settings` scene forces on and tints wallpaper-side,
        // letting `Surface.canvas` fill the whole window for one seamless surface. The `⌘,` that a
        // `Settings` scene brings is lost with it; the popover handles that key itself (see
        // `MenuKeyboard.swift`).
        Window("gbar Settings", id: "gbar.settings") {
            SettingsView(store: appDelegate.store)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}

/// Invisible helper living in the scene graph: hides its own window on launch, then opens the
/// Settings window whenever the status item posts `.gbarOpenSettings`. `WindowActivator` inside
/// `SettingsView` owns the focus + agent-demotion dance once the window appears.
private struct SettingsOpener: View {
    /// Never seen, but it has to be a normal window size. At 1×1 the window is smaller than its own
    /// title bar, SwiftUI and AppKit keep correcting each other's size, and on macOS 26 AppKit ends
    /// that loop with an exception on the first launch after an install.
    static let size = CGSize(width: 200, height: 100)

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .frame(width: Self.size.width, height: Self.size.height)
            .background(WindowHider())
            .onReceive(NotificationCenter.default.publisher(for: .gbarOpenSettings)) { _ in
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "gbar.settings")
            }
    }
}

/// Neutralizes the opener's host window so the scene stays alive (feeding `SettingsOpener`)
/// without ever showing a stray window: transparent, offscreen, non-interactive, ordered out,
/// and excluded from state restoration so macOS can't resurrect it visible on the next launch.
private struct WindowHider: NSViewRepresentable {
    /// Hides the window as soon as it's attached, before it is first drawn, so it can't flash up.
    private final class HidingView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.alphaValue = 0
        }
    }

    func makeNSView(context _: Context) -> NSView {
        let view = HidingView()
        Task { @MainActor in Self.hide(view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context _: Context) {
        Self.hide(nsView.window)
    }

    @MainActor
    private static func hide(_ window: NSWindow?) {
        guard let window else { return }
        window.isRestorable = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderOut(nil)
    }
}
