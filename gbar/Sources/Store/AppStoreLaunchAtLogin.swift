import Foundation

// MARK: - Launch at login

extension AppStore {
    /// Re-read the OS login-item state and publish it for the Settings UI. No-op when no service
    /// is wired (tests/previews without one). Called at launch and when gbar regains focus, so a
    /// change made in System Settings ▸ General ▸ Login Items is reflected in the toggle.
    func refreshLaunchAtLoginStatus() {
        guard let launchAtLogin else { return }
        let isEnabled = launchAtLogin.isEnabled
        // Changed in System Settings meanwhile, so why it didn't work here no longer matters.
        if isEnabled != launchAtLoginEnabled { launchAtLoginError = nil }
        launchAtLoginEnabled = isEnabled
    }

    /// Register or unregister gbar as a login item, then mirror the OS's *actual* resulting state
    /// (never the requested value) so the toggle can't show something the OS didn't reach, and say
    /// why in `launchAtLoginError` if it isn't the requested one. If an enable is blocked because the
    /// user previously disabled gbar in Login Items (`.requiresApproval` — a register call can't
    /// clear it), send them there to flip it on.
    func setLaunchAtLogin(_ enabled: Bool) {
        guard let launchAtLogin else { return }
        var reason: String?
        do {
            try launchAtLogin.setEnabled(enabled)
        } catch {
            let action = enabled ? "register" : "unregister"
            Log.store.error("launch-at-login \(action) failed: \(error.localizedDescription, privacy: .public)")
            reason = error.localizedDescription
        }
        launchAtLoginEnabled = launchAtLogin.isEnabled
        guard launchAtLoginEnabled != enabled else {
            launchAtLoginError = nil
            return
        }
        if enabled, launchAtLogin.requiresApproval {
            launchAtLoginError = "macOS is blocking this. Turn gbar on in System Settings ▸ General ▸ Login Items."
            launchAtLogin.openLoginItemsSettings()
        } else {
            let failure = "Couldn't turn launch at login \(enabled ? "on" : "off")"
            launchAtLoginError = reason.map { "\(failure): \($0)" } ?? "\(failure)."
        }
    }
}
