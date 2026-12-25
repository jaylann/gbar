import SwiftUI

/// An issue row, driven by the live `SearchIssue` model. Same layout as `PRRow`: bold
/// title, dim meta, colored state glyph. A trailing author avatar stands in for assignee
/// until that data is wired.
struct IssueRow: View {
    let issue: SearchIssue
    var isStarred = false

    var body: some View {
        RowScaffold(
            title: issue.title,
            meta: meta,
            icon: { StateBadge(state: GitHubState(issue: issue), size: .small) },
            trailing: {
                if let user = issue.user {
                    Avatar(login: user.login, url: user.avatarURL.flatMap(URL.init))
                }
            }
        )
    }

    var meta: MetaLine {
        MetaLine(isStarred: isStarred, items: [
            .repo(issue.repositorySlug, number: issue.number),
            .lastUpdate(of: issue),
        ])
    }
}

#if DEBUG
#Preview("IssueRow") {
    VStack(spacing: 2) {
        HoverRow { IssueRow(issue: .previewOpenIssue) }
        HoverRow(isFocused: true) { IssueRow(issue: .previewClosedIssue) }
    }
    .padding(Theme.Spacing.sm)
    .frame(width: 380)
}
#endif
