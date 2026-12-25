import SwiftUI

/// The one layout behind every list row: a fixed icon column, a bold one-line title over a dim
/// `MetaLine`, and optional trailing details. Rows only say what goes in, so titles, repo names
/// and separators line up across the PR, issue, inbox, CI and release lists.
struct RowScaffold<Icon: View, Trailing: View>: View {
    let title: String
    /// Regular weight for rows that have been dealt with (a read notification).
    var isEmphasized = true
    /// A short neutral pill behind the title, e.g. "pre-release".
    var tag: String?
    let meta: MetaLine
    @ViewBuilder let icon: () -> Icon
    @ViewBuilder let trailing: () -> Trailing

    private var titleFont: Font {
        Theme.Typography.rowTitle.weight(isEmphasized ? .semibold : .regular)
    }

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.sm) {
            icon()
                .font(Theme.Typography.caption)
                .frame(width: Theme.Layout.rowIconWidth)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Theme.Spacing.xs) {
                    Text(title)
                        .font(titleFont)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .gbTruncationTooltip(title, font: titleFont)
                    if let tag {
                        Text(tag)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, Theme.Spacing.xs)
                            .background(Surface.controlFill, in: Capsule())
                            .fixedSize()
                    }
                }
                meta
            }
            // Before the trailing details, so one that can do without (see `PRRow`) gives way first.
            .layoutPriority(1)

            Spacer(minLength: Theme.Spacing.sm)

            HStack(spacing: Theme.Spacing.sm) { trailing() }
        }
    }
}

/// The dim second line of a row: the star marker, then its items with one `·` between them.
struct MetaLine: View {
    enum Item {
        /// Plain words: an author, a reason, a workflow, a trigger.
        case text(String)
        /// A repo slug, with the PR/issue number when the row is about one.
        case repo(String, number: Int? = nil)
        /// A git ref (branch or tag): monospaced and link-tinted.
        case ref(String)
        case age(Date)
        /// The age of the last update, for lists that are sorted by it.
        case updated(Date)

        /// The age a PR or issue row shows: the last update, which their lists are sorted by. If
        /// GitHub left it out, the row falls back to the creation date and doesn't claim an update.
        static func lastUpdate(of issue: SearchIssue) -> Self {
            issue.updatedAt.map(updated) ?? .age(issue.createdAt)
        }
    }

    var isStarred = false
    let items: [Item]

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xs) {
            StarMarker(isStarred: isStarred)
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                if index > 0 {
                    Text(verbatim: "·").accessibilityHidden(true)
                }
                segment(item)
            }
        }
        .font(Theme.Typography.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    /// Numbers and ages keep their full width; names and refs give way when space runs out.
    @ViewBuilder
    private func segment(_ item: Item) -> some View {
        switch item {
        case let .text(text):
            Text(verbatim: text)
        case let .repo(slug, number):
            Text(verbatim: slug)
            if let number {
                Text(verbatim: Self.label(forNumber: number))
                    .font(Theme.Typography.mono)
                    .fixedSize()
            }
        case let .ref(name):
            Text(verbatim: name)
                .font(Theme.Typography.mono)
                .foregroundStyle(Theme.Palette.link)
        case let .age(date):
            RelativeAge(date: date)
                .fixedSize()
        case let .updated(date):
            RelativeAge(date: date, event: "Updated")
                .fixedSize()
        }
    }

    /// `#4821`. A plain string on purpose: `Text("#\(number)")` formats the number for the
    /// locale, which turned it into `#4.821` or `#4,821`.
    static func label(forNumber number: Int) -> String {
        "#\(number)"
    }
}

#if DEBUG
#Preview("RowScaffold") {
    VStack(spacing: 2) {
        HoverRow {
            RowScaffold(
                title: "Every row type shares this layout",
                tag: "pre-release",
                meta: MetaLine(isStarred: true, items: [
                    .repo("jaylann/gbar", number: 4821), .ref("stage"), .text("push"), .age(.now),
                ]),
                icon: { Image(systemName: "bell").foregroundStyle(.secondary) },
                trailing: { UnseenDot(isUnseen: true) }
            )
        }
    }
    .padding(Theme.Spacing.sm)
    .frame(width: 420)
}
#endif
