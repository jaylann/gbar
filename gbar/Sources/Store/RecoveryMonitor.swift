import AppKit
import Network

/// The seam through which the store hears that a failed refresh is worth trying again. A protocol
/// (not the concrete `RecoveryMonitor`) so `AppStore` stays testable — a spy can report a wake or a
/// returning network without either happening.
@MainActor
protocol RecoveryMonitoring: AnyObject {
    /// Whether the network looks usable right now.
    var isOnline: Bool { get }
    /// Called each time the Mac wakes up or the network comes back. Both usually happen together;
    /// the receiver folds them into one (see `AppStore.recoveryDetected`).
    var onRecovery: (() -> Void)? { get set }
}

/// Watches `NWPathMonitor` and the workspace's wake notification. Both report on the main queue.
@MainActor
final class RecoveryMonitor: RecoveryMonitoring {
    var onRecovery: (() -> Void)?

    /// Optimistic until the first path report, which `NWPathMonitor` sends right after `start()`
    /// with the current state. That report is no recovery: online stays online.
    private(set) var isOnline = true

    private let pathMonitor = NWPathMonitor()

    /// Start listening. Separate from `init` so tests can feed `pathChanged` without a live monitor.
    func start() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let isOnline = path.status == .satisfied
            MainActor.assumeIsolated { self?.pathChanged(isOnline: isOnline) }
        }
        pathMonitor.start(queue: .main)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onRecovery?() }
        }
    }

    func pathChanged(isOnline: Bool) {
        let cameBack = isOnline && !self.isOnline
        self.isOnline = isOnline
        if cameBack { onRecovery?() }
    }
}
