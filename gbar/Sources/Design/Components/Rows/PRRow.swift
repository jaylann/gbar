import SwiftUI

/// A pull-request row, driven by the live `SearchIssue` model. Mimestream's weight
/// hierarchy: the title is bold and central; repo · number · author · age recede into
/// a dim meta line; only the state badge and CI dot carry color. CI status and diff
/// stats are optional — they light up when that data is there.
struct PRRow: View {
    let issue: SearchIssue
    var ci: CIStatus?
    var additions: Int?
    var deletions: Int?
    var isStarred = false
    /// Set for a moment after the viewer approved or merged the PR: takes the place of the
    /// trailing details with a checkmark and this word.
    var confirmation: String?

    var body: some View {
        RowScaffold(
            title: issue.title,
            meta: meta,
            icon: { StateBadge(state: GitHubState(issue: issue), size: .small) },
            trailing: {
                if let confirmation {
                    Label(confirmation, systemImage: "checkmark.circle.fill")
                        .font(Theme.Typography.caption.weight(.medium))
                        .foregroundStyle(Theme.Palette.open)
                        .fixedSize()
                } else {
                    details
                }
            }
        )
    }

    var meta: MetaLine {
        var items: [MetaLine.Item] = [.repo(issue.repositorySlug, number: issue.number)]
        if let login = issue.user?.login { items.append(.text(login)) }
        items.append(.lastUpdate(of: issue))
        return MetaLine(isStarred: isStarred, items: items)
    }

    private var details: some View {
        HStack(spacing: 0) {
            if let additions, let deletions {
                // Only where there is room for it: never at the cost of the title, which already
                // shrinks for the quick actions.
                ViewThatFits(in: .horizontal) {
                    DiffStat(additions: additions, deletions: deletions)
                        .padding(.trailing, Theme.Spacing.sm)
                    Color.clear.frame(width: 0, height: 0)
                }
            }
            HStack(spacing: Theme.Spacing.sm) {
                if let ci {
                    CIStatusIndicator(status: ci)
                        .frame(width: Theme.Layout.rowIconWidth)
                }
                if let user = issue.user {
                    Avatar(login: user.login, url: user.avatarURL.flatMap(URL.init))
                }
            }
        }
    }
}

#if DEBUG
#Preview("PRRow") {
    VStack(spacing: 2) {
        HoverRow { PRRow(issue: .previewOpenPR, ci: .success, additions: 42, deletions: 7) }
        HoverRow { PRRow(issue: .previewDraftPR, ci: .pending) }
        HoverRow { PRRow(issue: .previewOpenPR, ci: .success, confirmation: "Approved") }
        HoverRow(isFocused: true) { PRRow(issue: .previewMergedPR, additions: 3, deletions: 0) }
    }
    .padding(Theme.Spacing.sm)
    .frame(width: 380)
}
#endif
