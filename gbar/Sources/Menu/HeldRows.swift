import Foundation

/// Rows the viewer just acted on, kept in the lists for as long as their action runs.
///
/// The store drops a merged PR or a read notification the moment GitHub confirms it, outside any
/// animation (its other writes are background refreshes, which must not animate). Shown directly,
/// the row is gone at once, with no room for a success mark. So the menu holds a row before the
/// action starts and lists it at its old place even after the store has dropped it; releasing it
/// inside `withAnimation` is then what makes it leave (see `MenuContentView.holdingRows`).
///
/// A held row the store still has is not touched: after a failed action, releasing changes nothing.
struct HeldRows {
    private struct Slot<Row: Identifiable> {
        let row: Row
        let index: Int
    }

    private var sections: [LoadedSection.ID: [Slot<AccountItem>]] = [:]
    private var notifications: [Slot<AccountNotification>] = []
    /// Rows that are already fading while they still take up their space, which is how a row
    /// leaves under Reduce Motion: fade first, then the gap closes without moving.
    private(set) var fading: Set<String> = []

    /// Hold the rows with these ids, remembering their place in the lists as currently shown.
    mutating func hold(_ ids: Set<String>, sections: [LoadedSection], notifications: [AccountNotification]) {
        for section in sections {
            self.sections[section.id, default: []] += Self.slots(for: ids, in: section.items)
        }
        self.notifications += Self.slots(for: ids, in: notifications)
    }

    mutating func release(_ ids: Set<String>) {
        sections = sections
            .mapValues { $0.filter { !ids.contains($0.row.id) } }
            .filter { !$0.value.isEmpty }
        notifications.removeAll { ids.contains($0.row.id) }
        fading.subtract(ids)
    }

    mutating func fade(_ ids: Set<String>) {
        fading.formUnion(ids)
    }

    /// `loaded` with the held rows it has lost put back. `isInScope` keeps a held row from showing
    /// under another account's filter, or after its account was removed.
    func restoring(_ loaded: [LoadedSection], isInScope: (Account) -> Bool) -> [LoadedSection] {
        guard !sections.isEmpty else { return loaded }
        return loaded.map { section in
            guard let slots = sections[section.id] else { return section }
            var restored = section
            restored.items = Self.restoring(section.items, slots.filter { isInScope($0.row.account) })
            return restored
        }
    }

    func restoring(
        _ loaded: [AccountNotification], isInScope: (Account) -> Bool
    )
    -> [AccountNotification] {
        guard !notifications.isEmpty else { return loaded }
        return Self.restoring(loaded, notifications.filter { isInScope($0.row.account) })
    }

    private static func slots<Row: Identifiable>(for ids: Set<String>, in rows: [Row]) -> [Slot<Row>]
    where Row.ID == String {
        rows.enumerated().filter { ids.contains($0.element.id) }.map { Slot(row: $0.element, index: $0.offset) }
    }

    private static func restoring<Row: Identifiable>(_ rows: [Row], _ slots: [Slot<Row>]) -> [Row] {
        var result = rows
        // Lowest place first, so each later one lands behind the rows already put back.
        for slot in slots.sorted(by: { $0.index < $1.index }) where !result.contains(where: { $0.id == slot.row.id }) {
            result.insert(slot.row, at: min(slot.index, result.count))
        }
        return result
    }
}
