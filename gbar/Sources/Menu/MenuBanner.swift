import SwiftUI

/// A quiet notice beside a tab's rows: what went wrong, what's missing or what is under way, with
/// an optional way to act on it. Never replaces the rows.
struct MenuBanner: View {
    enum Style {
        case warning
        case progress
        /// Nothing is wrong, so no warning sign.
        case hint
    }

    let message: String
    var style = Style.warning
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            switch style {
            case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.Palette.pending)
            case .progress: ProgressView().controlSize(.small)
            case .hint: Image(systemName: "info.circle").foregroundStyle(.secondary)
            }
            Text(message)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .help(message)
            if let actionTitle, let action {
                Spacer(minLength: Theme.Spacing.sm)
                Button(actionTitle, action: action)
                    .lineLimit(1)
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
        MenuBanner(message: "Starting reconnect…", style: .progress)
        MenuBanner(message: "Some organizations are hidden.", style: .hint)
    }
    .frame(width: Theme.Layout.popoverWidth)
}
#endif
