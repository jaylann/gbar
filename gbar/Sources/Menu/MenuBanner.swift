import SwiftUI

/// A quiet notice above a tab's content: what went wrong or what's missing, with an optional way to
/// fix it. Never replaces the rows below it.
struct MenuBanner: View {
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.Palette.pending)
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
        MenuBanner(message: "Couldn't reach github.com. Check your connection.")
        MenuBanner(message: "Session expired — reconnect in Settings.", actionTitle: "Reconnect") {}
    }
    .frame(width: Theme.Layout.popoverWidth)
}
#endif
