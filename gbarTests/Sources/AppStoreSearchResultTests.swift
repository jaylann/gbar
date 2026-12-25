import XCTest
@testable import gbar

/// Search answers that don't show everything, from the wire to the store: GitHub gave up on time
/// (`incomplete_results`), or left out organizations that need single sign-on (`X-GitHub-SSO`).
@MainActor
final class AppStoreSearchResultTests: XCTestCase {
    private let query = "is:open is:pr"

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    /// One account and one saved query, over the live client.
    private func makeStore() throws -> (AppStore, SpyNotifier) {
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        let account = Account(login: "octocat", avatarURL: nil, kind: .oauth, apiBaseURL: url)
        let store = AppStore(apiBaseURL: url, accounts: [account], makeAPI: { baseURL, token in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockURLProtocol.self]
            return GitHubClient(baseURL: baseURL, token: token, session: URLSession(configuration: config))
        })
        store.savedQueries = [SearchQuery.Section(id: "q", title: "Mine", query: query, kind: .prs)]
        let spy = SpyNotifier()
        store.notifier = spy
        return (store, spy)
    }

    /// Poll once with search answering `ids` (newest first), everything else empty.
    private func poll(
        _ store: AppStore,
        ids: [Int],
        incomplete: Bool = false,
        status: Int = 200,
        headers: [String: String] = [:]
    ) async {
        let now = Date()
        let items = ids.enumerated().map { index, id in
            let updated = ISO8601DateFormatter().string(from: now.addingTimeInterval(TimeInterval(-60 * index)))
            return """
            {"id": \(id), "number": \(id), "title": "PR \(id)", "state": "open",
             "html_url": "https://github.com/octo/repo/pull/\(id)",
             "created_at": "2026-01-01T00:00:00Z", "updated_at": "\(updated)",
             "repository_url": "https://api.github.com/repos/octo/repo",
             "pull_request": {"html_url": null, "merged_at": null}}
            """
        }
        let search = """
        {"total_count": \(ids.count), "incomplete_results": \(incomplete), "items": [\(items.joined(separator: ","))]}
        """
        MockURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let isSearch = url.path == "/search/issues"
            let json = isSearch ? search : url.path == "/graphql" ? #"{"data": {}}"# : "[]"
            let response = HTTPURLResponse(
                url: url,
                statusCode: isSearch ? status : 200,
                httpVersion: nil,
                headerFields: isSearch ? headers : [:]
            )
            return try (XCTUnwrap(response), Data(json.utf8))
        }
        await store.refresh()
        await store.awaitChecksHydration()
    }

    private func ids(_ store: AppStore) -> [Int] {
        store.sections.first?.items.map(\.issue.id) ?? []
    }

    // MARK: - incomplete_results

    func testIncompleteAnswerKeepsTheRowsItLeavesOut() async throws {
        let (store, _) = try makeStore()
        await poll(store, ids: [1, 2, 3])

        await poll(store, ids: [2], incomplete: true)

        XCTAssertEqual(Set(ids(store)), [1, 2, 3])
    }

    func testCompleteAnswerDropsTheRowsItLeavesOut() async throws {
        let (store, _) = try makeStore()
        await poll(store, ids: [1, 2, 3])
        await poll(store, ids: [2], incomplete: true)

        await poll(store, ids: [2])

        XCTAssertEqual(ids(store), [2])
    }

    func testRowMissingFromAnIncompleteAnswerIsNotNewLater() async throws {
        let (store, spy) = try makeStore()
        await poll(store, ids: [1, 2])

        await poll(store, ids: [1], incomplete: true)
        await poll(store, ids: [1, 2])
        XCTAssertEqual(spy.posts, [])

        await poll(store, ids: [3, 1, 2], incomplete: true)
        XCTAssertEqual(spy.posts.count, 1, "what it does show can still be new")
    }

    /// Whatever the very first answer misses hasn't just appeared when a complete one follows.
    func testIncompleteFirstAnswerDoesNotSeed() async throws {
        let (store, spy) = try makeStore()
        await poll(store, ids: [1], incomplete: true)

        await poll(store, ids: [1, 2, 3])
        XCTAssertEqual(spy.posts, [])

        await poll(store, ids: [4, 1, 2, 3])
        XCTAssertEqual(spy.posts.count, 1)
    }

    /// A broad search over many repos can run out of time on every poll. Waiting for a complete
    /// answer would mean never saying a word about it.
    func testSearchThatIsAlwaysIncompleteStillAnnounces() async throws {
        let (store, spy) = try makeStore()
        await poll(store, ids: [1], incomplete: true)
        await poll(store, ids: [2], incomplete: true)
        XCTAssertEqual(spy.posts, [], "two looks make the baseline")

        await poll(store, ids: [3, 1], incomplete: true)

        XCTAssertEqual(spy.posts.count, 1)
        XCTAssertTrue(try XCTUnwrap(spy.posts.first).body.contains("#3"))
    }

    /// While a search keeps timing out, rows only ever add up. They stay within what one complete
    /// answer could hold, the newest first.
    func testKeptRowsStayWithinOnePage() async throws {
        let (store, _) = try makeStore()
        await poll(store, ids: Array(1...50))

        await poll(store, ids: Array(101...110), incomplete: true)

        XCTAssertEqual(ids(store).count, GitHubClient.searchPageSize)
        XCTAssertTrue(Set(ids(store)).isSuperset(of: 101...110))
    }

    // MARK: - X-GitHub-SSO

    private let partial = ["X-GitHub-SSO": "partial-results; organizations=21955855,20582480"]

    func testHiddenOrganizationsAreANoticeAndNoError() async throws {
        let (store, _) = try makeStore()

        await poll(store, ids: [1], headers: partial)

        XCTAssertEqual(store.ssoLimitedAccountsInView.map(\.login), ["octocat"])
        XCTAssertNotNil(store.ssoNotice)
        XCTAssertNil(store.lastErrorMessage)
        XCTAssertEqual(ids(store), [1])

        await poll(store, ids: [1, 2])
        XCTAssertNil(store.ssoNotice, "the token has been authorized")
    }

    /// A failed poll knows nothing about organizations, and its error is shown as always.
    func testNoticeSurvivesAFailedPollNextToItsError() async throws {
        let (store, _) = try makeStore()
        await poll(store, ids: [1], headers: partial)

        await poll(store, ids: [], status: 502)

        XCTAssertNotNil(store.ssoNotice)
        XCTAssertEqual(store.lastErrorMessage, "Failed to load Mine.")
    }

    /// On a refusal the same header asks for authorization, but nothing was left out of an answer.
    func testRequiredHeaderOnARefusalIsAPlainError() async throws {
        let (store, _) = try makeStore()

        await poll(
            store,
            ids: [],
            status: 403,
            headers: ["X-GitHub-SSO": "required; url=https://github.com/orgs/x/sso"]
        )

        XCTAssertNil(store.ssoNotice)
        XCTAssertNotNil(store.lastErrorMessage)
    }

    func testNoticeIsPerAccountAndFollowsTheFilter() async throws {
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        let accounts = ["alice", "bob"].map {
            Account(login: $0, avatarURL: nil, kind: .oauth, apiBaseURL: url)
        }
        let store = AppStore(apiBaseURL: url, accounts: accounts, makeAPI: { _, token in
            FakeGitHubAPI(hidesOrganizations: token == "bob")
        })
        store.tokenForAccount = { $0.login }
        store.useFakeAuth(vault: TokenVault())
        store.tokenForAccount = { $0.login }
        await store.refresh()

        XCTAssertTrue(try XCTUnwrap(store.ssoNotice).contains("bob"))
        store.accountFilter = "alice"
        XCTAssertNil(store.ssoNotice)
        store.accountFilter = "bob"
        XCTAssertNotNil(store.ssoNotice)
        store.accountFilter = nil
        store.removeAccount(id: "bob")
        XCTAssertNil(store.ssoNotice)
    }
}
