import SwiftUI

/// A notification-inbox row, driven by a local display model mapped from the `/notifications`
/// API. Timeline layout (Ivory-style): type icon, subject title, dim reason · repo · time,
/// unread dot.
struct NotificationRow: View {
    struct Model: Identifiable {
        enum Reason {
            case reviewRequested
            case mention
            case assigned
            case stateChange
            case ciActivity
            case released
            case commented

            var label: String {
                switch self {
                case .reviewRequested: "Review requested"
                case .mention: "Mentioned you"
                case .assigned: "Assigned to you"
                case .stateChange: "State changed"
                case .ciActivity: "CI activity"
                case .released: "New release"
                case .commented: "New comment"
                }
            }
        }

        let id: String
        let repo: String
        let title: String
        let reason: Reason
        let date: Date
        var isUnread: Bool
        var symbol = "bell"
        var isStarred = false
    }

    let model: Model

    var body: some View {
        RowScaffold(
            title: model.title,
            isEmphasized: model.isUnread,
            meta: MetaLine(isStarred: model.isStarred, items: [
                .text(model.reason.label),
                .repo(model.repo),
                .age(model.date),
            ]),
            icon: {
                Image(systemName: model.symbol)
                    .foregroundStyle(model.isUnread ? Theme.Palette.link : .secondary)
            },
            trailing: {
                if model.isUnread {
                    UnseenDot(isUnseen: true)
                }
            }
        )
    }
}

#if DEBUG
#Preview("NotificationRow") {
    VStack(spacing: 2) {
        HoverRow {
            NotificationRow(model: .init(
                id: "1",
                repo: "jaylann/gbar",
                title: "Add device-flow token refresh",
                reason: .reviewRequested,
                date: Date(timeIntervalSinceNow: -900),
                isUnread: true,
                symbol: "arrow.triangle.pull"
            ))
        }
        HoverRow {
            NotificationRow(model: .init(
                id: "2",
                repo: "jaylann/gbar",
                title: "Popover flickers on first open",
                reason: .mention,
                date: Date(timeIntervalSinceNow: -14400),
                isUnread: false,
                symbol: "smallcircle.filled.circle"
            ))
        }
    }
    .padding(Theme.Spacing.sm)
    .frame(width: 380)
}
#endif
