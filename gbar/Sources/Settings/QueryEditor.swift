import Observation
import SwiftUI

/// The saved query open in the Queries pane, kept as a draft apart from the stored list. Nothing
/// typed reaches the list before it is committed, so a poll never runs half a query. And the fields
/// go by the query's id, never by its position, so deleting or moving rows under an open editor
/// can't send a text field looking for a row that is gone.
@MainActor
@Observable
final class QueryEditor {
    /// What the editor shows; nil while every row is collapsed.
    private(set) var draft: SearchQuery.Section?

    @ObservationIgnored
    private let store: AppStore

    init(store: AppStore) {
        self.store = store
    }

    /// Open a query, saving the one that was open.
    func open(_ id: SearchQuery.Section.ID) {
        commit()
        draft = store.savedQueries.first { $0.id == id }
    }

    /// Append an empty query and open it. Returns its id, so the caller can focus its title.
    func add() -> SearchQuery.Section.ID {
        let id = store.addSavedQuery()
        open(id)
        return id
    }

    /// Save what has been typed and keep the editor open: the pane or its window is going away.
    func commit() {
        guard let draft else { return }
        store.updateSavedQuery(draft)
    }

    /// Save what has been typed and collapse the row.
    func close() {
        commit()
        draft = nil
    }

    /// Return in one of the fields: done once the query is complete, until then just save it.
    func submit() {
        if draft?.isRunnable == true { close() } else { commit() }
    }

    /// Delete a query, open or not. An open draft of it goes too, instead of being saved.
    func delete(_ id: SearchQuery.Section.ID) {
        if draft?.id == id { draft = nil }
        store.deleteSavedQuery(id: id)
    }

    /// One field of `section`, the open draft. A text field on its way out can still read and write
    /// once. By then another query may be open, or none: it reads what it showed last, and what it
    /// writes goes nowhere.
    func binding<Value: Sendable>(
        _ field: WritableKeyPath<SearchQuery.Section, Value> & Sendable,
        of section: SearchQuery.Section
    )
    -> Binding<Value> {
        Binding {
            let current = self.draft.flatMap { $0.id == section.id ? $0 : nil } ?? section
            return current[keyPath: field]
        } set: { newValue in
            guard self.draft?.id == section.id else { return }
            self.draft?[keyPath: field] = newValue
        }
    }
}
