import SwiftUI

/// What can be done with one row of a user-ordered settings list (saved queries, watched repos).
struct ListRowActions {
    /// The row's position and the number of rows, which decide where it can still go.
    let index: Int
    let count: Int
    let removeTitle: String
    let moveUp: () -> Void
    let moveDown: () -> Void
    let remove: () -> Void

    var canMoveUp: Bool {
        index > 0
    }

    var canMoveDown: Bool {
        index < count - 1
    }
}

extension View {
    /// Offer the row's actions on a right-click and to VoiceOver. The buttons that slide in on hover
    /// are out of reach for anyone who doesn't use a pointer.
    func listRowActions(_ actions: ListRowActions) -> some View {
        contextMenu {
            Button("Move up", action: actions.moveUp).disabled(!actions.canMoveUp)
            Button("Move down", action: actions.moveDown).disabled(!actions.canMoveDown)
            Divider()
            Button(actions.removeTitle, role: .destructive, action: actions.remove)
        }
        .accessibilityActions {
            if actions.canMoveUp { Button("Move up", action: actions.moveUp) }
            if actions.canMoveDown { Button("Move down", action: actions.moveDown) }
            Button(actions.removeTitle, action: actions.remove)
        }
    }
}

/// The same actions as icon buttons, for the slot a `HoverRow` reveals under the pointer.
struct ListRowControls: View {
    let actions: ListRowActions

    var body: some View {
        HStack(spacing: 2) {
            button("Move up", symbol: "chevron.up", action: actions.moveUp).disabled(!actions.canMoveUp)
            button("Move down", symbol: "chevron.down", action: actions.moveDown).disabled(!actions.canMoveDown)
            button(actions.removeTitle, symbol: "trash", role: .destructive, action: actions.remove)
        }
    }

    private func button(
        _ title: String,
        symbol: String,
        role: ButtonRole? = nil,
        action: @escaping () -> Void
    )
    -> some View {
        Button(role: role, action: action) {
            Image(systemName: symbol)
        }
        .buttonStyle(GBButtonStyle(variant: .icon))
        .gbTooltip(title)
        .accessibilityLabel(title)
    }
}
