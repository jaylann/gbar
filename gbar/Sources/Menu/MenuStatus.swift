import SwiftUI

/// The strip above a tab's content, shown whether or not the tab has rows: the last error, or an
/// expired session and its way back. While a reconnect runs it carries the device code, which has
/// to stay readable — the popover closes when the browser opens, and the user comes back to look
/// the code up.
struct StatusBanner: View {
    let store: AppStore
    let openSettings: () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        switch store.reauthStatus {
        case .idle:
            if store.sessionExpired {
                expiredBanner(store.lastErrorMessage ?? AuthErrorCopy.sessionExpired)
            } else if let message = store.lastErrorMessage {
                MenuBanner(message: message)
            }
        case .starting:
            MenuBanner(message: "Starting reconnect…", isProgress: true)
        case let .awaitingAuthorization(code):
            DeviceCodeCard(code: code)
                .padding(.horizontal, Theme.Spacing.md)
                .padding(.vertical, Theme.Spacing.xs)
        case .finishing:
            MenuBanner(message: "Signed in. Loading…", isProgress: true)
        case let .failed(message):
            MenuBanner(message: message, actionTitle: "Try again") {
                store.startReconnect(accountID: store.reauthAccountID, openURL: openURL)
            }
        }
    }

    @ViewBuilder
    private func expiredBanner(_ message: String) -> some View {
        if store.canReconnect, let account = store.expiredAccount {
            MenuBanner(message: message, actionTitle: "Reconnect \(account.login)") {
                store.startReconnect(accountID: account.id, openURL: openURL)
            }
        } else {
            MenuBanner(message: message, actionTitle: "Open Settings", action: openSettings)
        }
    }
}

/// The session-expired takeover, for when there is nothing on screen to keep. When the expired
/// account can reconnect in place (OAuth + a known client ID), offer a one-click device-flow
/// "Reconnect <login>" that re-auths without leaving the popover; otherwise (a PAT, or no stored
/// client ID) fall back to opening Settings. `reauthStatus` drives the states in between.
struct ReconnectState: View {
    let store: AppStore
    let openSettings: () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        switch store.reauthStatus {
        case .idle:
            if store.canReconnect, let account = store.expiredAccount {
                ErrorStateView(kind: .authExpired, retryTitle: "Reconnect \(account.login)") {
                    store.startReconnect(accountID: account.id, openURL: openURL)
                }
            } else {
                ErrorStateView(kind: .authExpired, retryTitle: "Open Settings", onRetry: openSettings)
            }
        case .starting:
            ErrorStateView(kind: .authExpired, messageOverride: "Starting reconnect…")
        case let .awaitingAuthorization(code):
            VStack(spacing: 0) {
                ErrorStateView(kind: .authExpired, messageOverride: "Approve gbar in the browser to reconnect.")
                DeviceCodeCard(code: code)
                    .padding(.horizontal, Theme.Spacing.lg)
            }
        case .finishing:
            LoadingView(fillsHeight: true)
                .padding(.horizontal, Theme.Spacing.sm)
                .padding(.vertical, Theme.Spacing.xs)
        case let .failed(message):
            ErrorStateView(kind: .authExpired, messageOverride: message, retryTitle: "Try again") {
                store.startReconnect(accountID: store.reauthAccountID, openURL: openURL)
            }
        }
    }
}

extension AppStore {
    /// Kick off an in-place device-flow reconnect from a view, opening the verification page via
    /// the environment's `openURL` (the store itself stays UI-framework-light).
    func startReconnect(accountID: Account.ID?, openURL: OpenURLAction) {
        Task { await reconnect(accountID: accountID) { url in openURL(url) } }
    }
}
