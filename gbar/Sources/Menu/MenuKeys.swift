import AppKit

/// What the keyboard does in the menu, as plain rules without a view: which command a key press means,
/// which row ↑/↓ lands on, and what Esc closes. `MenuKeyboard.swift` feeds them real key events.
///
/// Approving and merging are deliberately missing: no key press does either from the list.
enum MenuCommand: Equatable {
    case select(RowStep)
    case openSelection
    case closeTopmost
    case show(MenuTab)
    case search
    case refresh
    case settings

    /// The text field that has the caret, because it decides who gets the arrow keys and Return.
    enum TypingTarget {
        case nothing
        /// The search field: ↑/↓ and Return still drive the list below it.
        case search
        /// The approval comment. Its keys are its own.
        case comment
    }

    init?(_ press: MenuKeyPress, typingIn target: TypingTarget) {
        switch (press.modifiers, press.key) {
        case ([], .escape): self = .closeTopmost
        case ([], .up) where target != .comment: self = .select(.up)
        case ([], .down) where target != .comment: self = .select(.down)
        case ([], .enter) where target != .comment: self = .openSelection
        case let (.command, .digit(number)) where MenuTab.allCases.indices.contains(number - 1):
            self = .show(MenuTab.allCases[number - 1])
        case (.command, .character("f")): self = .search
        case (.command, .character("r")): self = .refresh
        case (.command, .character(",")): self = .settings
        default: return nil
        }
    }

    /// Whether holding the key down repeats it. Only walking through the rows does: a held Return
    /// would open the page over and over, a held Esc would close everything at once.
    var repeats: Bool {
        if case .select = self { true } else { false }
    }
}

/// One key press, reduced to what the rules look at.
struct MenuKeyPress: Equatable {
    enum Key: Equatable {
        case up
        case down
        case enter
        case escape
        /// The number row by position, so ⌘1-5 work on layouts that need Shift for digits.
        case digit(Int)
        case character(String)
    }

    let key: Key
    var modifiers: NSEvent.ModifierFlags = []
    var isRepeat = false
}

extension MenuKeyPress {
    init(_ event: NSEvent) {
        // `characters` rather than `charactersIgnoringModifiers`: with ⌘ held it is the Latin letter
        // the menus go by, also on a Cyrillic or Dvorak-QWERTY layout.
        key = Self.key(code: event.keyCode, characters: event.characters ?? "")
        // Arrow keys carry flags of their own (function, numeric pad), and Caps Lock doesn't matter.
        modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        isRepeat = event.isARepeat
    }

    static func key(code: UInt16, characters: String) -> Key {
        switch code {
        case 126: .up
        case 125: .down
        case 36,
             76: .enter // Return, and Enter on the number pad
        case 53: .escape
        case 18: .digit(1)
        case 19: .digit(2)
        case 20: .digit(3)
        case 21: .digit(4)
        case 23: .digit(5)
        default: .character(characters.lowercased())
        }
    }
}

// MARK: - Selected row

/// Names one row of the menu. The item's own id is not enough: a PR can be listed in two sections.
struct MenuRowID: Hashable {
    /// The section or tab the row is listed in.
    let list: String
    let item: String
}

enum RowStep {
    case up
    case down
}

/// Where the keyboard selection goes. It is a row's id, not its place, so a refresh that adds rows
/// above leaves it on the same row.
enum RowSelection {
    /// The row one step further, stopping at both ends. Without a selection, ↓ starts at the top and
    /// ↑ at the bottom.
    static func next(from selected: MenuRowID?, _ step: RowStep, in rows: [MenuRowID]) -> MenuRowID? {
        guard let index = selected.flatMap(rows.firstIndex(of:)) else {
            return step == .down ? rows.first : rows.last
        }
        switch step {
        case .up: return rows[max(index - 1, 0)]
        case .down: return rows[min(index + 1, rows.count - 1)]
        }
    }

    /// The selection after the list changed from `old` to `new`: the same row, or if that one is
    /// gone the nearest one below it that is still there, else the nearest above.
    static func surviving(_ selected: MenuRowID?, from old: [MenuRowID], to new: [MenuRowID]) -> MenuRowID? {
        guard let selected else { return nil }
        let remaining = Set(new)
        if remaining.contains(selected) { return selected }
        guard let index = old.firstIndex(of: selected) else { return nil }
        return old[index...].first(where: remaining.contains) ?? old[..<index].last(where: remaining.contains)
    }
}

// MARK: - Esc

/// What Esc closes, one press at a time.
enum MenuLayer {
    /// A row's merge picker or approval comment.
    case rowControls
    case search
    case menu

    static func topmost(rowControlsOpen: Bool, searchOpen: Bool) -> Self {
        if rowControlsOpen { return .rowControls }
        return searchOpen ? .search : .menu
    }
}
