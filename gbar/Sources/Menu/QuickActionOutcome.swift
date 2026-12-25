import Foundation

/// Whether the quick action that just returned went through, which decides if its row shows the
/// success checkmark.
///
/// `AppStore.approve` and `merge` don't report a result, so this reads what they leave behind, right
/// after they return. Each check needs a positive trace, not just the absence of an error. When in
/// doubt the answer is no: a missing checkmark is harmless, a wrong one is not.
@MainActor
enum QuickActionOutcome {
    /// A merge removes the PR from every section; a failed one keeps it and sets a message.
    static func didMerge(_ item: AccountItem, in store: AppStore) -> Bool {
        store.lastErrorMessage == nil
            && !store.sections.contains { $0.items.contains { $0.id == item.id } }
    }

    /// An approval clears the message and refetches the PR's gate, which then names the viewer
    /// as an approver.
    static func didApprove(_ item: AccountItem, in store: AppStore) -> Bool {
        store.lastErrorMessage == nil && store.gate(for: item)?.alreadyApproved == true
    }
}
