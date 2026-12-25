import SwiftUI

/// A GitHub Actions workflow-run row. Reuses the check-row visual language (`CIStatusIndicator`
/// + mono branch + trailing duration) but surfaces signal the PR-scoped checks can't: the run's
/// trigger (push / schedule / manual dispatch) and runs on branches with no PR. Driven by a
/// local display model so the view stays free of the wire type.
struct ActionRunRow: View {
    struct Model: Identifiable {
        let id: String
        let repo: String
        /// The run's human title (commit / PR title), falling back to the workflow name.
        let title: String
        /// The workflow name (e.g. "CI"), shown in the meta line.
        let workflow: String
        let branch: String?
        /// Trigger event, humanized (e.g. "push", "schedule", "manual").
        let event: String
        let status: CIStatus
        let date: Date
        var duration: String?
        var isStarred = false
    }

    let model: Model

    var body: some View {
        RowScaffold(
            title: model.title,
            meta: meta,
            icon: { CIStatusIndicator(status: model.status) },
            trailing: { DurationText(model.duration) }
        )
    }

    private var meta: MetaLine {
        var items: [MetaLine.Item] = [.repo(model.repo), .text(model.workflow)]
        if let branch = model.branch { items.append(.ref(branch)) }
        items += [.text(model.event), .age(model.date)]
        return MetaLine(isStarred: model.isStarred, items: items)
    }
}

#if DEBUG
#Preview("ActionRunRow") {
    VStack(spacing: 2) {
        HoverRow {
            ActionRunRow(model: .init(
                id: "1",
                repo: "jaylann/gbar",
                title: "Fix keychain ACL prompt",
                workflow: "CI",
                branch: "stage",
                event: "push",
                status: .success,
                date: Date(timeIntervalSinceNow: -600),
                duration: "1m 42s"
            ))
        }
        HoverRow {
            ActionRunRow(model: .init(
                id: "2",
                repo: "jaylann/gbar",
                title: "Nightly",
                workflow: "Scheduled",
                branch: "main",
                event: "schedule",
                status: .failure,
                date: Date(timeIntervalSinceNow: -3600),
                duration: "3m 08s"
            ))
        }
        HoverRow(isFocused: true) {
            ActionRunRow(model: .init(
                id: "3",
                repo: "jaylann/gbar",
                title: "Release",
                workflow: "Release",
                branch: nil,
                event: "manual",
                status: .pending,
                date: Date(timeIntervalSinceNow: -60),
                duration: nil
            ))
        }
    }
    .padding(Theme.Spacing.sm)
    .frame(width: 400)
}
#endif
