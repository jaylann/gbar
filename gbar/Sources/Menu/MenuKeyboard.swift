import AppKit
import SwiftUI

/// Carries out what `MenuKeys.swift` decides.
extension MenuContentView {
    /// `content` with the key presses hooked up and the selection kept on a row that is there.
    func withKeyboard(_ content: some View) -> some View {
        // Only listed while a row is selected, so this costs nothing extra otherwise.
        let rows: [MenuRowID] = selection == nil ? [] : visibleRows
        return content
            .onChange(of: selectedTab) { selection = nil }
            .onChange(of: trimmedSearch) { selection = nil }
            .onChange(of: rows) { old, new in
                selection = RowSelection.surviving(selection, from: old, to: new)
            }
            // Set again when the setting changes, because the handlers read it as it was when set.
            .onChange(of: reduceMotion, initial: true) {
                keys.onKey = handleKey
                keys.onClose = menuClosed
            }
    }

    /// Leave nothing behind that a key press or a click could set off when the menu opens again. Its
    /// view stays alive in between.
    private func menuClosed() {
        selection = nil
        rowControls.menuClosed()
        store.actionError = nil
    }

    /// Handle a key press in the popover. False leaves it to whatever has the focus.
    func handleKey(_ press: MenuKeyPress, isTyping: Bool) -> Bool {
        let target: MenuCommand.TypingTarget = !isTyping ? .nothing : searchFocused ? .search : .comment
        guard let command = MenuCommand(press, typingIn: target) else { return false }
        guard !press.isRepeat || command.repeats else { return true }
        switch command {
        case .closeTopmost:
            closeTopmost()
        case .settings:
            openSettings()
        case _ where !store.isSignedIn:
            return false // the rest needs a list, and there is none without an account
        case let .select(step):
            selection = RowSelection.next(from: selection, step, in: visibleRows)
        case .openSelection:
            guard let url = selection.flatMap(pageURL(of:)) else { return false }
            openURL(url)
        case let .show(tab):
            selectedTabRaw = tab.rawValue
        case .search:
            openSearch()
        case .refresh:
            if !store.isRefreshing { Task { await store.refresh() } }
        }
        return true
    }

    private func closeTopmost() {
        let rows = Set(visibleRows)
        switch MenuLayer.topmost(rowControlsOpen: rowControls.isOpen(in: rows), searchOpen: isSearching) {
        case .rowControls: rowControls.closeNewest(in: rows)
        case .search: closeSearch()
        case .menu: closeMenu()
        }
    }
}

/// The merge pickers and approval comments that are open right now, so Esc can close the newest one.
/// Their state stays with the row they belong to; a row only reports that it has something open.
@MainActor
final class OpenRowControls {
    private struct Controls {
        let row: MenuRowID
        let close: () -> Void
        let menuClosed: () -> Void
    }

    private var open: [Controls] = []

    /// `close` is what Esc does, `menuClosed` what is left to do when the whole menu closes.
    func opened(_ row: MenuRowID, close: @escaping () -> Void, menuClosed: @escaping () -> Void) {
        closed(row)
        open.append(Controls(row: row, close: close, menuClosed: menuClosed))
    }

    func closed(_ row: MenuRowID) {
        open.removeAll { $0.row == row }
    }

    /// Whether one of `rows` has something open. Rows of the other tabs don't count: they are not on
    /// screen.
    func isOpen(in rows: Set<MenuRowID>) -> Bool {
        open.contains { rows.contains($0.row) }
    }

    func closeNewest(in rows: Set<MenuRowID>) {
        open.last { rows.contains($0.row) }?.close()
    }

    /// The menu has closed, and with it the rows of every tab.
    func menuClosed() {
        for controls in open {
            controls.menuClosed()
        }
    }
}

/// Sees every key press in the popover before the focused view does. `StatusItemController` runs it
/// for as long as the popover is open; the popover's view stays alive in between, so it can't tell.
///
/// An event monitor, because the two SwiftUI ways don't cover the menu: `.onKeyPress` needs a focused
/// view and nothing has the focus when the popover opens, and `.keyboardShortcut` never gets the arrow
/// keys, Return or Esc while a text field has the caret, where ↑/↓ have to keep driving the list.
@MainActor
final class MenuKeyMonitor {
    /// Set by the menu. Returns whether the press was used. `isTyping` says that a text field has the
    /// caret.
    var onKey: ((_ press: MenuKeyPress, _ isTyping: Bool) -> Bool)?
    /// Set by the menu. Called once each time the popover has closed.
    var onClose: (() -> Void)?
    /// True while the popover is open.
    private(set) var isRunning = false
    private var monitor: Any?

    /// Call it once the popover is on screen. Nothing has the focus then: showing it, `NSPopover` puts
    /// the caret back into an approval comment that had it before, and the next Return would send that.
    func start(in window: NSWindow) {
        stop()
        window.makeFirstResponder(nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            let press = MenuKeyPress(event)
            let windowNumber = event.windowNumber
            let isUsed = MainActor.assumeIsolated {
                guard let self, let window, window.windowNumber == windowNumber else { return false }
                return self.handle(press, in: window)
            }
            return isUsed ? nil : event
        }
        isRunning = true
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard isRunning else { return }
        isRunning = false
        onClose?()
    }

    private func handle(_ press: MenuKeyPress, in window: NSWindow) -> Bool {
        // The field editor that stands in for whichever text field is being edited.
        let editor = window.firstResponder as? NSTextView
        // Mid-composition (an input method, a dead key) Return and Esc belong to the composition.
        if editor?.hasMarkedText() == true { return false }
        return onKey?(press, editor?.isEditable == true) ?? false
    }
}
