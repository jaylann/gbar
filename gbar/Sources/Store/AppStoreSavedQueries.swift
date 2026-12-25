import Foundation

// MARK: - Saved queries

extension AppStore {
    /// Append a fresh, empty saved query for the user to fill in, and return its id. The UUID keeps
    /// it distinct from the baseline sections (so badge/actionable semantics are unaffected).
    func addSavedQuery() -> SearchQuery.Section.ID {
        let section = SearchQuery.Section(id: UUID().uuidString, title: "", query: "", kind: nil)
        savedQueries.append(section)
        return section.id
    }

    /// Replace the saved query with the same id. Does nothing if it has been deleted meanwhile.
    func updateSavedQuery(_ section: SearchQuery.Section) {
        guard let index = savedQueries.firstIndex(where: { $0.id == section.id }),
              savedQueries[index] != section
        else { return }
        savedQueries[index] = section
    }

    func deleteSavedQuery(id: SearchQuery.Section.ID) {
        savedQueries.removeAll { $0.id == id }
    }

    func moveSavedQuery(from source: IndexSet, to destination: Int) {
        savedQueries.move(fromOffsets: source, toOffset: destination)
    }

    /// The default queries that have been deleted. The badge and the "Needs review" filter go by
    /// their fixed ids, so a hand-made copy of one doesn't bring those back.
    var missingDefaultQueries: [SearchQuery.Section] {
        SearchQuery.defaults.filter { section in !savedQueries.contains { $0.id == section.id } }
    }

    /// Put the deleted default queries back, after everything the user has now. Edited defaults and
    /// custom queries stay as they are.
    func restoreDefaultQueries() {
        savedQueries += missingDefaultQueries
    }
}
