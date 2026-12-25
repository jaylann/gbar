import SwiftUI

/// A quiet notice above a tab's content: what went wrong, what's missing or what is under way, with
/// an optional way to act on it. Never replaces the rows below it.
struct MenuBanner: View {
    let message: String
    /// Show a spinner instead of the warning sign.
    var isProgress = false
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            if isProgress {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.Palette.pending)
            }
            Text(message)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .help(message)
            if let actionTitle, let action {
                Spacer(minLength: Theme.Spacing.sm)
                Button(actionTitle, action: action)
                    .buttonStyle(GBButtonStyle(variant: .secondary))
            }
        }
        .font(Theme.Typography.caption)
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.vertical, Theme.Spacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#if DEBUG
#Preview("MenuBanner") {
    VStack(spacing: 0) {
        MenuBanner(message: "Couldn't reach github.com. Check your connection and try again.")
        MenuBanner(message: AuthErrorCopy.sessionExpired, actionTitle: "Reconnect octocat") {}
        MenuBanner(message: "Starting reconnect…", isProgress: true)
    }
    .frame(width: Theme.Layout.popoverWidth)
}
#endif
