import AppKit

/// Tells a click that is meant for a row's inline controls from the second half of the double-click
/// that opened them. They appear right under the pointer, so that one would approve or merge at once.
struct ClickGuard {
    private var openedAt = -TimeInterval.infinity

    mutating func controlsOpened(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        openedAt = now
    }

    /// False for as long as the system would still count a click as part of a double-click.
    func accepts(
        at now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        doubleClick interval: TimeInterval = NSEvent.doubleClickInterval
    )
    -> Bool {
        now - openedAt >= interval
    }
}
