import SwiftUI

/// What the menu's status strip has to say. Only the most pressing thing, in this order: a running
/// reconnect, a failed action, an expired session (and why the last reconnect failed), an error, a
/// quiet hint.
enum StatusNotice: Hashable {
    case startingReconnect
    case enterCode(String)
    case finishingReconnect
    case actionFailed(String)
    case reconnectFailed(String)
    case expired(String)
    case error(String)
    /// Nothing is wrong, but something is missing that the user could get.
    case hint(String)
}

extension AppStore {
    var statusNotice: StatusNotice? {
        switch reauthStatus {
        case .starting: .startingReconnect
        case let .awaitingAuthorization(code): .enterCode(code)
        case .finishing: .finishingReconnect
        case .failed,
             .idle: actionError.map(StatusNotice.actionFailed) ?? settledNotice
        }
    }

    /// What there is to say with nothing under way and no action to answer for.
    private var settledNotice: StatusNotice? {
        if case let .failed(message) = reauthStatus { return .reconnectFailed(message) }
        if sessionExpired { return .expired(lastErrorMessage ?? AuthErrorCopy.sessionExpired) }
        return lastErrorMessage.map(StatusNotice.error) ?? ssoNotice.map(StatusNotice.hint)
    }
}

/// The strip along the bottom of the popover, on every tab. While a reconnect runs it carries the
/// device code, which has to stay readable — the popover closes when the browser opens, and the user
/// comes back to look the code up.
///
/// It lies over the end of the list, so it needs a background of its own, and the list needs room to
/// scroll out from under it (see `MenuContentView.statusStrip`).
struct StatusBanner: View {
    let store: AppStore
    let notice: StatusNotice?
    let openSettings: () -> Void
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottom) {
            if let notice {
                // One strip whatever it says. It grows and shrinks as an opaque block and only its
                // content fades, so the list never shines through. It is as high without a button
                // (28 pt) as with one.
                ZStack {
                    content(for: notice)
                        .id(notice)
                        .transition(Motion.revealInGap(reduceMotion))
                }
                .frame(maxWidth: .infinity, minHeight: 28 + Theme.Spacing.xs * 2)
                .background(Surface.canvas)
                .overlay(alignment: .top) { Divider() }
                .transition(Motion.reveal(reduceMotion, from: .bottom))
            }
        }
        .frame(maxWidth: .infinity)
        // What it says changes with a background refresh, so it brings its own animation. The list
        // is outside of it and stays still.
        .animation(Motion.moving(reduceMotion, Motion.fade), value: notice)
    }

    @ViewBuilder
    private func content(for notice: StatusNotice) -> some View {
        switch notice {
        case .startingReconnect:
            MenuBanner(
                message: "Starting reconnect…", style: .progress, actionTitle: "Cancel", action: store.cancelReconnect
            )
        case let .enterCode(code):
            DeviceCodeCard(code: code, host: store.reconnectHost, onCancel: store.cancelReconnect)
                .padding(.horizontal, Theme.Spacing.md)
                .padding(.vertical, Theme.Spacing.sm)
        case .finishingReconnect:
            MenuBanner(message: "Signed in. Loading…", style: .progress)
        case let .reconnectFailed(message):
            MenuBanner(message: message, actionTitle: "Try again") {
                store.startReconnect(accountID: store.reauthAccountID, openURL: openURL)
            }
        case let .expired(message):
            expiredBanner(message)
        case let .actionFailed(message),
             let .error(message):
            MenuBanner(message: message)
        case let .hint(message):
            MenuBanner(message: message, style: .hint)
        }
    }

    @ViewBuilder
    private func expiredBanner(_ message: String) -> some View {
        if store.canReconnect, let account = store.expiredAccount {
            // The usual text sends people to Settings, but the way back is right here.
            let text = message == AuthErrorCopy.sessionExpired ? "Session expired." : message
            MenuBanner(message: text, actionTitle: "Reconnect \(account.login)") {
                store.startReconnect(accountID: account.id, openURL: openURL)
            }
        } else {
            MenuBanner(message: message, actionTitle: "Open Settings…", action: openSettings)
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            switch store.reauthStatus {
            case .idle:
                if store.canReconnect, let account = store.expiredAccount {
                    ErrorStateView(kind: .authExpired, retryTitle: "Reconnect \(account.login)") {
                        store.startReconnect(accountID: account.id, openURL: openURL)
                    }
                } else {
                    ErrorStateView(kind: .authExpired, retryTitle: "Open Settings…", onRetry: openSettings)
                }
            case .starting:
                ErrorStateView(
                    kind: .authExpired,
                    messageOverride: "Starting reconnect…",
                    retryTitle: "Cancel",
                    onRetry: store.cancelReconnect
                )
            case let .awaitingAuthorization(code):
                ErrorStateView(
                    kind: .authExpired, messageOverride: "Approve gbar on \(store.reconnectHost) to reconnect."
                )
                DeviceCodeCard(code: code, host: store.reconnectHost, onCancel: store.cancelReconnect)
                    .padding(.horizontal, Theme.Spacing.lg)
                    .transition(Motion.revealInGap(reduceMotion))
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
        .animation(Motion.moving(reduceMotion, Motion.fade), value: store.reauthStatus)
    }
}

extension AppStore {
    /// How to show `lastErrorMessage` when there is nothing else to show.
    var errorKind: ErrorStateView.Kind {
        if isRateLimited { return .rateLimited }
        let isUnreachable = accounts.contains { lastErrorMessage == AuthErrorCopy.unreachable($0.apiBaseURL) }
        return isUnreachable ? .network : .generic
    }

    /// Where the user has to enter the code of the running reconnect.
    var reconnectHost: String {
        let account = accounts.first { $0.id == reauthAccountID }
        return AuthErrorCopy.hostName(account?.apiBaseURL ?? apiBaseURL)
    }

    /// Kick off an in-place device-flow reconnect from a view, opening the verification page via
    /// the environment's `openURL` (the store itself stays UI-framework-light).
    func startReconnect(accountID: Account.ID?, openURL: OpenURLAction) {
        guard !isReconnecting else { return }
        reconnectTask?.cancel()
        reconnectTask = Task { await reconnect(accountID: accountID) { url in openURL(url) } }
    }
}
