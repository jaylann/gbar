import SwiftUI

/// Marks one connected account as expired in the accounts pane and takes it through its reconnect.
/// Follows the store's `reauthStatus` while that is about this account, so a reconnect started from
/// the menu shows up here too.
struct ExpiredSessionView: View {
    let store: AppStore
    let account: Account
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The store runs one reconnect at a time; another account's progress is not this one's.
    private var progress: ReauthStatus {
        store.reauthAccountID == account.id ? store.reauthStatus : .idle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            switch progress {
            case .idle:
                if store.canReconnect(account) {
                    notice("Session expired.", actionTitle: "Reconnect")
                } else {
                    ValidationHint(message: "Session expired. Add this account again below.")
                }
            case .starting:
                working("Starting reconnect…") {
                    Spacer(minLength: 0)
                    Button("Cancel", action: store.cancelReconnect)
                        .buttonStyle(GBButtonStyle(variant: .secondary))
                }
            case let .awaitingAuthorization(code):
                DeviceCodeCard(code: code, host: store.reconnectHost, onCancel: store.cancelReconnect)
                    .transition(Motion.revealInGap(reduceMotion))
            case .finishing:
                working("Signed in. Loading…") { EmptyView() }
            case let .failed(message):
                notice(message, actionTitle: "Try again")
            }
        }
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.bottom, Theme.Spacing.sm)
    }

    private func notice(_ message: String, actionTitle: String) -> some View {
        HStack(spacing: Theme.Spacing.sm) {
            ValidationHint(message: message)
            Spacer(minLength: 0)
            Button(actionTitle) { store.startReconnect(accountID: account.id, openURL: openURL) }
                .buttonStyle(GBButtonStyle(variant: .secondary))
                .disabled(store.isReconnecting)
                .accessibilityLabel("\(actionTitle), \(account.login)")
        }
    }

    private func working(_ message: String, @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: Theme.Spacing.xs) {
            ProgressView().controlSize(.small)
            Text(message)
            trailing()
        }
        .font(Theme.Typography.caption)
        .foregroundStyle(.secondary)
    }
}
