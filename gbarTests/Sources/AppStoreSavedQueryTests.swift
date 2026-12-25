import XCTest
@testable import gbar

/// What happens around the saved queries themselves: editing one, leaving one unfinished.
@MainActor
final class AppStoreSavedQueryTests: XCTestCase {
    private let edited = "is:open is:pr label:urgent"

    private func makeStore() throws -> (AppStore, SpyNotifier) {
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        let account = Account(login: "octocat", avatarURL: nil, kind: .oauth, apiBaseURL: url)
        let store = AppStore(apiBaseURL: url, accounts: [account], makeAPI: { _, _ in FakeGitHubAPI() })
        let spy = SpyNotifier()
        store.notifier = spy
        return (store, spy)
    }

    /// Poll once, with the edited query matching `ids` and every other query nothing.
    private func poll(_ store: AppStore, edited ids: [Int], original: [Int] = []) async {
        var fake = FakeGitHubAPI()
        fake.resultsByQuery = [
            edited: ids.map { .stub(id: $0, number: $0) },
            SearchQuery.defaults[0].query: original.map { .stub(id: $0, number: $0) },
        ]
        store.makeAPI = { [fake] _, _ in fake }
        await store.refresh()
    }

    // MARK: - Baselines follow the query text

    /// An edited query keeps its id. Its first results are a new question's old answers, not news.
    func testEditedQueryDoesNotAnnounceWhatItAlreadyMatches() async throws {
        let (store, spy) = try makeStore()
        await poll(store, edited: [], original: [1])

        store.savedQueries[0].query = edited
        await poll(store, edited: [10, 11, 12])
        XCTAssertEqual(spy.posts, [])

        await poll(store, edited: [10, 11, 12, 13])
        XCTAssertEqual(spy.posts.count, 1, "from then on, new matches are news")
        XCTAssertTrue(try XCTUnwrap(spy.posts.first).body.contains("#13"))
    }

    /// Going back to an earlier text is an edit like any other.
    func testReturningToAnEarlierTextIsSilentToo() async throws {
        let (store, spy) = try makeStore()
        let original = store.savedQueries[0].query
        await poll(store, edited: [], original: [1])
        store.savedQueries[0].query = edited
        await poll(store, edited: [10])

        store.savedQueries[0].query = original
        await poll(store, edited: [], original: [1, 2, 3])

        XCTAssertEqual(spy.posts, [])
    }

    /// A query that was deleted and comes back under its old id starts over as well.
    func testDeletedQueryThatComesBackIsSilent() async throws {
        let (store, spy) = try makeStore()
        await poll(store, edited: [], original: [1])
        let deleted = store.savedQueries.removeFirst()
        await poll(store, edited: [], original: [1, 2])

        store.savedQueries.append(deleted)
        await poll(store, edited: [], original: [1, 2, 3])

        XCTAssertEqual(spy.posts, [])
    }

    // MARK: - Unfinished queries

    /// The editor says a query needs a title and a search to appear in the menu.
    func testUntitledQueryDoesNotRun() async throws {
        let (store, _) = try makeStore()
        store.savedQueries = [SearchQuery.Section(id: "x", title: "  ", query: "is:open is:pr", kind: nil)]
        let fake = FakeGitHubAPI(defaultResult: [.stub(id: 1)])
        store.makeAPI = { _, _ in fake }

        await store.refresh()

        XCTAssertEqual(fake.recorder.searchCount, 0)
        XCTAssertTrue(store.sections.isEmpty)
    }

    // MARK: - Restoring the defaults

    /// The badge counts the section with the fixed id, so a query typed in again doesn't bring it
    /// back.
    func testRestoringDefaultsBringsBackTheBadge() async throws {
        let (store, _) = try makeStore()
        let custom = SearchQuery.Section(id: "custom", title: "Mine", query: "is:open", kind: nil)
        store.savedQueries.removeAll { $0.id == "review-requested" || $0.id == "assigned-issues" }
        store.savedQueries[0].title = "My own title"
        store.savedQueries.append(custom)
        XCTAssertEqual(store.missingDefaultQueries.map(\.id), ["review-requested", "assigned-issues"])

        store.restoreDefaultQueries()

        XCTAssertEqual(
            store.savedQueries.map(\.id),
            ["assigned-prs", "created-prs", "custom", "review-requested", "assigned-issues"]
        )
        XCTAssertEqual(store.savedQueries[0].title, "My own title", "an edited default stays edited")
        XCTAssertTrue(store.missingDefaultQueries.isEmpty)
        store.restoreDefaultQueries()
        XCTAssertEqual(store.savedQueries.count, 5, "nothing is added twice")

        await poll(store, edited: [], original: [1, 2])
        XCTAssertEqual(store.badgeCount, 2)
    }

    // MARK: - Reading them back

    private func decode(_ json: String) -> [SearchQuery.Section] {
        AppStore.decodeSavedQueries(from: Data(json.utf8))
    }

    /// One entry this build can't read used to throw all of them away and put the defaults in.
    func testOneUnreadableQueryDoesNotCostTheOthers() {
        let sections = decode("""
        [
          {"id": "a", "title": "A", "query": "is:pr"},
          {"id": "b", "title": "B"},
          {"id": "c", "title": "C", "query": "is:issue", "kind": "discussions"},
          {"id": "d", "title": "D", "query": "is:issue", "kind": "issues"}
        ]
        """)

        XCTAssertEqual(sections.map(\.id), ["a", "d"])
    }

    /// v0.6.0 ran queries without a title. Stored ones get their search as the title, so an update
    /// doesn't silently take a section out of the menu.
    func testUntitledQueryFromAnOlderVersionKeepsRunning() {
        let sections = decode("""
        [
          {"id":"assigned-prs","title":"Assigned PRs","query":"is:open is:pr assignee:@me"},
          {"id":"5F0E8A3C-7C1B-4B7E-9C39-3D1F0B8E2A11","title":"","query":" is:open is:pr label:bug ","kind":"prs"},
          {"id":"A2D47B60-0B0E-4D0B-8E0C-6B7C1C3A9F02","title":"  ","query":""}
        ]
        """)

        XCTAssertEqual(sections.map(\.title), ["Assigned PRs", "is:open is:pr label:bug", "  "])
        XCTAssertEqual(sections.map(\.isRunnable), [true, true, false])
        XCTAssertEqual(sections[1].query, " is:open is:pr label:bug ")
        XCTAssertEqual(sections[1].kind, .prs)
    }

    func testEmptyListIsAChoiceAndAnUnreadableOneIsNot() {
        XCTAssertEqual(decode("[]"), [])
        XCTAssertEqual(decode(#"[{"id": "b"}]"#), SearchQuery.defaults)
        XCTAssertEqual(decode("garbage"), SearchQuery.defaults)
    }
}
