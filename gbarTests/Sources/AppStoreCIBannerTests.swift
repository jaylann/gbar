import XCTest
@testable import gbar

/// When "CI passed" / "CI failed" is announced. The result belongs to a commit, so a new commit's
/// result is news even when it is the same as the last one's.
@MainActor
final class AppStoreCIBannerTests: XCTestCase {
    private enum Outcome {
        case passed
        case failed
        case running
        case skipped

        var run: CheckRun {
            switch self {
            case .passed: .stub(id: 1, conclusion: "success")
            case .failed: .stub(id: 1, conclusion: "failure")
            case .running: .stub(id: 1, status: "in_progress", conclusion: nil)
            case .skipped: .stub(id: 1, conclusion: "skipped")
            }
        }
    }

    private func makeStore() throws -> (AppStore, SpyNotifier) {
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        let account = Account(login: "octocat", avatarURL: nil, kind: .oauth, apiBaseURL: url)
        let store = AppStore(apiBaseURL: url, accounts: [account], makeAPI: { _, _ in FakeGitHubAPI() })
        let spy = SpyNotifier()
        store.notifier = spy
        return (store, spy)
    }

    private func api(_ outcome: Outcome, on sha: String) -> FakeGitHubAPI {
        var fake = FakeGitHubAPI()
        fake.defaultResult = [.stub(id: 100, number: 7)]
        fake.pullRequestResult = .stub(number: 7, headSHA: sha)
        fake.checkRunsResult = [outcome.run]
        return fake
    }

    private func poll(_ store: AppStore, _ api: FakeGitHubAPI) async {
        store.makeAPI = { _, _ in api }
        await store.refresh()
        await store.awaitChecksHydration()
    }

    // MARK: - New commits

    func testSecondFailureOnANewCommitIsAnnounced() async throws {
        let (store, spy) = try makeStore()
        await poll(store, api(.failed, on: "aaa"))

        await poll(store, api(.failed, on: "bbb"))

        XCTAssertEqual(spy.posts.map(\.title), ["CI failed"])
    }

    /// The same over REST, which hosts without GraphQL depend on.
    func testSecondFailureOnANewCommitIsAnnouncedOverREST() async throws {
        let (store, spy) = try makeStore()
        store.useGraphQLBatch = false
        await poll(store, api(.failed, on: "aaa"))

        await poll(store, api(.failed, on: "bbb"))

        XCTAssertEqual(spy.posts.map(\.title), ["CI failed"])
    }

    func testSecondPassOnANewCommitIsAnnounced() async throws {
        let (store, spy) = try makeStore()
        await poll(store, api(.passed, on: "aaa"))

        await poll(store, api(.passed, on: "bbb"))

        XCTAssertEqual(spy.posts.map(\.title), ["CI passed"])
    }

    // MARK: - No news

    func testFirstSightOfAPRStaysQuiet() async throws {
        let (store, spy) = try makeStore()

        await poll(store, api(.failed, on: "aaa"))

        XCTAssertEqual(spy.posts, [])
    }

    func testSameCommitAndResultIsAnnouncedOnce() async throws {
        let (store, spy) = try makeStore()
        await poll(store, api(.running, on: "aaa"))

        for _ in 0..<3 {
            await poll(store, api(.failed, on: "aaa"))
        }

        XCTAssertEqual(spy.posts.map(\.title), ["CI failed"])
    }

    /// A row that outlived a failed query is an old answer: the PR may be merged by now. Its result
    /// is announced once GitHub lists the PR again.
    func testCarriedOverRowStaysQuietUntilItIsListedAgain() async throws {
        let (store, spy) = try makeStore()
        await poll(store, api(.running, on: "aaa"))

        var listsDown = api(.failed, on: "aaa")
        for section in SearchQuery.defaults {
            listsDown.errorsByQuery[section.query] = GitHubClient.ClientError.http(502)
        }
        await poll(store, listsDown)
        XCTAssertFalse(store.sections.flatMap(\.items).isEmpty, "the row is still there")
        XCTAssertEqual(spy.posts, [])

        await poll(store, api(.failed, on: "aaa"))
        XCTAssertEqual(spy.posts.map(\.title), ["CI failed"])
    }

    // MARK: - Re-runs

    func testRerunOnTheSameCommitGoesThroughPending() async throws {
        let (store, spy) = try makeStore()
        await poll(store, api(.failed, on: "aaa"))
        await poll(store, api(.running, on: "aaa"))
        XCTAssertEqual(spy.posts, [])

        await poll(store, api(.failed, on: "aaa"))

        XCTAssertEqual(spy.posts.map(\.title), ["CI failed"])
    }

    /// Neither passed nor failed (all skipped, or a list we couldn't read to the end) says nothing
    /// new about the commit, so the pass before and after it is one and the same.
    func testNeutralGapDoesNotRepeatTheResult() async throws {
        let (store, spy) = try makeStore()
        await poll(store, api(.passed, on: "aaa"))
        await poll(store, api(.skipped, on: "aaa"))

        await poll(store, api(.passed, on: "aaa"))

        XCTAssertEqual(spy.posts, [])
    }
}
