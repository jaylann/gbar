import SwiftUI

/// A release row — a "what shipped" digest entry for a watched repo. Tag/version in mono (like a
/// branch name), a prerelease pill when relevant, and a shipped-age meta line. Driven by a local
/// display model so the view stays free of the wire type.
struct ReleaseRow: View {
    struct Model: Identifiable {
        let id: String
        let repo: String
        /// The release's human title, falling back to the tag when the name is blank.
        let title: String
        let tag: String
        let date: Date
        var isPrerelease = false
        var isStarred = false
    }

    let model: Model

    var body: some View {
        RowScaffold(
            title: model.title,
            tag: model.isPrerelease ? "pre-release" : nil,
            meta: MetaLine(isStarred: model.isStarred, items: [
                .repo(model.repo),
                .ref(model.tag),
                .age(model.date),
            ]),
            icon: { Image(systemName: "shippingbox.fill").foregroundStyle(Theme.Palette.merged) },
            trailing: { EmptyView() }
        )
    }
}

#if DEBUG
#Preview("ReleaseRow") {
    VStack(spacing: 2) {
        HoverRow {
            ReleaseRow(model: .init(
                id: "1",
                repo: "jaylann/gbar",
                title: "v1.2.0 — Inbox & quick actions",
                tag: "v1.2.0",
                date: Date(timeIntervalSinceNow: -7200)
            ))
        }
        HoverRow(isFocused: true) {
            ReleaseRow(model: .init(
                id: "2",
                repo: "jaylann/gbar",
                title: "v1.3.0-beta.1",
                tag: "v1.3.0-beta.1",
                date: Date(timeIntervalSinceNow: -86400),
                isPrerelease: true
            ))
        }
    }
    .padding(Theme.Spacing.sm)
    .frame(width: 400)
}
#endif
