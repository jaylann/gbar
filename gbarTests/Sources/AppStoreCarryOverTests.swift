import XCTest
@testable import gbar

/// What stays on screen when a poll fails: the previous rows of whatever didn't answer, and only
/// those.
@MainActor
final class AppStoreCarryOverTests: XCTestCase {
    private let offline = URLError(.notConnectedToInternet)
    private let badGateway = GitHubClient.ClientError.http(502)
    private let reviewQuery = "is:open is:pr review-requested:@me"
    private let authoredQuery = "is:open is:pr author:@me"

    private func makeAccount(_ login: String, host: String = "https://api.github.com") throws -> Account {
        try Account(login: login, avatarURL: nil, kind: .oauth, apiBaseURL: XCTUnwrap(URL(string: host)))
    }

    private func makeStore(api: FakeGitHubAPI, accounts: [Account]? = nil) throws -> AppStore {
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        return try AppStore(
            apiBaseURL: url,
            accounts: accounts ?? [makeAccount("octocat")],
            makeAPI: { [api] _, _ in api }
        )
    }

    private func issueIDs(_ store: AppStore, section: String) -> [Int] {
        store.sections.first { $0.id == section }?.items.map(\.issue.id) ?? []
    }

    // MARK: - Sections and inbox

    func testOfflinePollKeepsRowsInboxAndBadge() async throws {
        var fake = FakeGitHubAPI()
        fake.resultsByQuery = [reviewQuery: SearchIssue.stubs(count: 3)]
        fake.notificationsResult = [.stub(id: "1")]
        let store = try makeStore(api: fake)
        await store.refresh()
        XCTAssertEqual(store.badgeCount, 3)

        store.makeAPI = { [offline] _, _ in FakeGitHubAPI(error: offline) }
        await store.refresh()

        XCTAssertEqual(issueIDs(store, section: "review-requested"), [0, 1, 2])
        XCTAssertEqual(store.notifications.map(\.notification.id), ["1"])
        XCTAssertEqual(store.badgeCount, 3)
        XCTAssertNotNil(store.lastErrorMessage)
    }

    /// Only the query that failed falls back to old rows; its siblings show what GitHub just said,
    /// including "nothing".
    func testFailedQueryKeepsOnlyItsOwnRows() async throws {
        var fake = FakeGitHubAPI()
        fake.resultsByQuery = [
            reviewQuery: [.stub(id: 1, number: 1)],
            authoredQuery: [.stub(id: 2, number: 2)],
        ]
        let store = try makeStore(api: fake)
        await store.refresh()

        var next = FakeGitHubAPI()
        next.errorsByQuery = [reviewQuery: badGateway]
        store.makeAPI = { [next] _, _ in next }
        await store.refresh()

        XCTAssertEqual(issueIDs(store, section: "review-requested"), [1])
        XCTAssertEqual(issueIDs(store, section: "created-prs"), [])
    }

    func testUnreachableAccountKeepsItsRowsNextToFreshOnes() async throws {
        let alice = try makeAccount("alice")
        let bob = try makeAccount("bob", host: "https://ghe.example.com/api/v3")
        var fake = FakeGitHubAPI()
        fake.resultsByQuery = [reviewQuery: [.stub(id: 1, number: 1)]]
        fake.notificationsResult = [.stub(id: "old")]
        let store = try makeStore(api: fake, accounts: [alice, bob])
        await store.refresh()

        var fresh = FakeGitHubAPI()
        fresh.resultsByQuery = [reviewQuery: [.stub(id: 2, number: 2)]]
        fresh.notificationsResult = [.stub(id: "new")]
        let dead = FakeGitHubAPI(error: offline)
        store.makeAPI = { [fresh] url, _ in url == bob.apiBaseURL ? dead : fresh }
        await store.refresh()

        let rows = try XCTUnwrap(store.sections.first { $0.id == "review-requested" }).items
        XCTAssertEqual(rows.map(\.id), ["alice#2", "bob#1"])
        XCTAssertEqual(store.notifications.map(\.id), ["alice#new", "bob#old"])
    }

    func testExpiredSessionKeepsItsRows() async throws {
        var fake = FakeGitHubAPI()
        fake.defaultResult = [.stub(id: 1, number: 1)]
        let store = try makeStore(api: fake)
        await store.refresh()

        store.makeAPI = { _, _ in FakeGitHubAPI(error: GitHubClient.ClientError.http(401)) }
        await store.refresh()

        XCTAssertTrue(store.sessionExpired)
        XCTAssertEqual(issueIDs(store, section: "review-requested"), [1])
    }

    // MARK: - Rows that must not survive

    /// An edited query keeps its id. Its old rows answer the old question.
    func testEditedQueryDropsItsOldRows() async throws {
        var fake = FakeGitHubAPI()
        fake.defaultResult = [.stub(id: 1, number: 1)]
        let store = try makeStore(api: fake)
        await store.refresh()

        store.savedQueries[0].query = "is:open is:pr label:urgent"
        store.makeAPI = { [offline] _, _ in FakeGitHubAPI(error: offline) }
        await store.refresh()

        XCTAssertEqual(issueIDs(store, section: "review-requested"), [])
        XCTAssertEqual(issueIDs(store, section: "created-prs"), [1], "the untouched query keeps its rows")
    }

    func testDeletedQueryDropsItsRows() async throws {
        var fake = FakeGitHubAPI()
        fake.defaultResult = [.stub(id: 1, number: 1)]
        let store = try makeStore(api: fake)
        await store.refresh()

        store.savedQueries.removeFirst()
        store.makeAPI = { [offline] _, _ in FakeGitHubAPI(error: offline) }
        await store.refresh()

        XCTAssertFalse(store.sections.contains { $0.id == "review-requested" })
    }

    func testRemovedAccountsRowsDoNotComeBack() async throws {
        let alice = try makeAccount("alice")
        let bob = try makeAccount("bob")
        var fake = FakeGitHubAPI()
        fake.defaultResult = [.stub(id: 1, number: 1)]
        fake.notificationsResult = [.stub(id: "1")]
        let store = try makeStore(api: fake, accounts: [alice, bob])
        store.useFakeAuth(vault: TokenVault())
        store.tokenForAccount = { _ in "token" }
        await store.refresh()

        store.removeAccount(id: bob.id)
        store.makeAPI = { [offline] _, _ in FakeGitHubAPI(error: offline) }
        await store.refresh()

        XCTAssertEqual(Set(store.sections.flatMap(\.items).map(\.account.login)), ["alice"])
        XCTAssertEqual(store.notifications.map(\.account.login), ["alice"])
    }

    /// The account id is the login, so the same login on another host must not inherit the rows.
    func testSameLoginOnAnotherHostStartsEmpty() async throws {
        var fake = FakeGitHubAPI()
        fake.defaultResult = [.stub(id: 1, number: 1)]
        fake.notificationsResult = [.stub(id: "1")]
        let store = try makeStore(api: fake)
        store.useFakeAuth(vault: TokenVault())
        await store.refresh()

        // Signing in on the other host works; everything after that fails.
        store.makeAPI = { [badGateway] _, _ in
            var api = FakeGitHubAPI(notificationsError: badGateway)
            for section in SearchQuery.defaults {
                api.errorsByQuery[section.query] = badGateway
            }
            return api
        }
        try await store.addAccount(
            token: "ghe-token",
            kind: .personalAccessToken,
            apiBaseURL: XCTUnwrap(URL(string: "https://ghe.example.com/api/v3"))
        )

        XCTAssertTrue(store.sections.allSatisfy(\.items.isEmpty))
        XCTAssertTrue(store.notifications.isEmpty)
    }

    func testMergedPRStaysGoneThroughAFailedPoll() async throws {
        var fake = FakeGitHubAPI()
        fake.defaultResult = SearchIssue.stubs(count: 2)
        let store = try makeStore(api: fake)
        await store.refresh()
        let merged = try XCTUnwrap(store.sections.first?.items.first)
        await store.merge(merged, method: .merge)

        store.makeAPI = { [offline] _, _ in FakeGitHubAPI(error: offline) }
        await store.refresh()

        XCTAssertEqual(issueIDs(store, section: "review-requested"), [1])
    }

    // MARK: - CI

    /// CI finished while we were offline. The baseline has to survive the gap, or the result counts
    /// as a first observation and nobody hears about it.
    func testCIResultDuringAnOutageStillNotifies() async throws {
        var fake = FakeGitHubAPI()
        fake.defaultResult = [.stub(id: 100, number: 7)]
        fake.checkRunsResult = [.stub(id: 1, status: "in_progress", conclusion: nil)]
        let store = try makeStore(api: fake)
        let spy = SpyNotifier()
        store.notifier = spy
        await store.refresh()
        await store.awaitChecksHydration()

        let dead = FakeGitHubAPI(error: offline)
        store.makeAPI = { _, _ in dead }
        await store.refresh()
        await store.awaitChecksHydration()

        XCTAssertEqual(store.prChecks[PRCheckKey(accountID: "octocat", prID: 100)]?.status, .pending)
        XCTAssertEqual(dead.recorder.batchCount, 0, "a host that didn't answer isn't asked for CI either")

        fake.checkRunsResult = [.stub(id: 1, conclusion: "failure")]
        store.makeAPI = { [fake] _, _ in fake }
        await store.refresh()
        await store.awaitChecksHydration()

        XCTAssertEqual(spy.posts.map(\.title), ["CI failed"])
    }

    // MARK: - Repo feeds

    private func feedStore() async throws -> AppStore {
        var fake = FakeGitHubAPI()
        fake.workflowRunsByRepo = ["octo/a": [.stub(id: 1)], "octo/b": [.stub(id: 2)]]
        fake.releasesByRepo = ["octo/a": [.stub(id: 10)], "octo/b": [.stub(id: 20)]]
        let store = try makeStore(api: fake)
        store.watchlist = ["octo/a", "octo/b"]
        await store.refresh()
        await store.awaitRepoFeedsHydration()
        XCTAssertEqual(Set(store.actionRuns.map(\.run.id)), [1, 2])
        return store
    }

    func testFailedFeedKeepsItsRows() async throws {
        let store = try await feedStore()

        var next = FakeGitHubAPI()
        next.feedErrorsByRepo = ["octo/a": badGateway]
        next.workflowRunsByRepo = ["octo/b": [.stub(id: 3)]]
        store.makeAPI = { [next] _, _ in next }
        await store.refresh()
        await store.awaitRepoFeedsHydration()

        XCTAssertEqual(Set(store.actionRuns.map(\.run.id)), [1, 3])
        XCTAssertEqual(store.releases.map(\.release.id), [10])
    }

    /// 404 and 403 are answers: the repo is gone, or this account may not see it.
    func testRefusedFeedIsEmpty() async throws {
        let store = try await feedStore()

        var next = FakeGitHubAPI()
        next.feedErrorsByRepo = [
            "octo/a": GitHubClient.ClientError.http(404),
            "octo/b": GitHubClient.ClientError.http(403),
        ]
        store.makeAPI = { [next] _, _ in next }
        await store.refresh()
        await store.awaitRepoFeedsHydration()

        XCTAssertTrue(store.actionRuns.isEmpty)
        XCTAssertTrue(store.releases.isEmpty)
    }

    /// Offline, no feed is even requested. What's there stays, minus a repo unwatched meanwhile.
    func testOfflinePollKeepsWatchedFeeds() async throws {
        let store = try await feedStore()

        store.watchlist = ["octo/b"]
        store.makeAPI = { [offline] _, _ in FakeGitHubAPI(error: offline) }
        await store.refresh()
        await store.awaitRepoFeedsHydration()

        XCTAssertEqual(store.actionRuns.map(\.run.id), [2])
        XCTAssertEqual(store.releases.map(\.release.id), [20])
    }

    // MARK: - Error state

    /// Clearing the error before the answer is in made every poll flash "Nothing needs you right
    /// now" at someone who is offline or signed out.
    func testErrorStateStaysUpWhileRefreshing() async throws {
        let fake = FakeGitHubAPI()
        let store = try makeStore(api: fake)
        store.markSessionExpired(accountID: "octocat")
        store.lastErrorMessage = "still broken"
        store.rateLimitedUntil = .distantFuture
        let seen = SeenState()
        // Runs on the main actor in the middle of the refresh, before anything has loaded.
        store.makeAPI = { [fake] _, _ in
            MainActor.assumeIsolated {
                seen.record(
                    expired: store.sessionExpired,
                    message: store.lastErrorMessage,
                    limited: store.isRateLimited
                )
            }
            return fake
        }

        await store.refresh()

        XCTAssertEqual(seen.expired, true)
        XCTAssertEqual(seen.message, "still broken")
        XCTAssertEqual(seen.limited, true)
        XCTAssertFalse(store.sessionExpired, "the refresh that got through clears it")
        XCTAssertNil(store.lastErrorMessage)
        XCTAssertNil(store.rateLimitedUntil)
    }
}

/// What the error fields said at one point in time. Only touched on the main actor.
private final class SeenState: @unchecked Sendable {
    private(set) var expired: Bool?
    private(set) var message: String?
    private(set) var limited: Bool?

    func record(expired: Bool, message: String?, limited: Bool) {
        self.expired = expired
        self.message = message
        self.limited = limited
    }
}
