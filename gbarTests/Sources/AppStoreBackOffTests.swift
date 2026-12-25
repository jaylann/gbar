import XCTest
@testable import gbar

/// Hosts that don't answer and limits that show up late: fewer requests, not more.
@MainActor
final class AppStoreBackOffTests: XCTestCase {
    private func makeStore(api: FakeGitHubAPI, host: String = "https://api.github.com") throws -> AppStore {
        let url = try XCTUnwrap(URL(string: host))
        let account = Account(login: "octocat", avatarURL: nil, kind: .oauth, apiBaseURL: url)
        return AppStore(apiBaseURL: url, accounts: [account], makeAPI: { [api] _, _ in api })
    }

    // MARK: - Unreachable host

    func testRequestsGiveUpAfterTwentySeconds() {
        XCTAssertEqual(GitHubClient.liveSession.configuration.timeoutIntervalForRequest, 20)
    }

    /// Every further request would run into the same timeout, one after the other.
    func testLoadStopsAtTheFirstConnectivityError() async throws {
        let fake = FakeGitHubAPI(error: URLError(.timedOut))
        let store = try makeStore(api: fake, host: "https://ghe.example.com/api/v3")

        await store.refresh()

        XCTAssertEqual(fake.recorder.searchCount, 1)
        XCTAssertEqual(fake.recorder.inboxCount, 0)
        XCTAssertEqual(fake.recorder.starredCount, 0)
        XCTAssertTrue(try XCTUnwrap(store.lastErrorMessage).contains("ghe.example.com"), "names the host")
    }

    /// GitHub blocks an account for a while after too many bad logins, valid token or not.
    func testLoadStopsAtTheFirstRejectedToken() async throws {
        let fake = FakeGitHubAPI(error: GitHubClient.ClientError.http(401))
        let store = try makeStore(api: fake)

        await store.refresh()

        XCTAssertEqual(fake.recorder.searchCount, 1)
        XCTAssertEqual(fake.recorder.inboxCount, 0)
        XCTAssertEqual(fake.recorder.starredCount, 0)
    }

    func testLoadContinuesPastAServerError() async throws {
        let fake = FakeGitHubAPI(error: GitHubClient.ClientError.http(502))
        let store = try makeStore(api: fake)

        await store.refresh()

        XCTAssertEqual(fake.recorder.searchCount, SearchQuery.defaults.count)
        XCTAssertEqual(fake.recorder.inboxCount, 1)
    }

    // MARK: - Limits during CI loading

    private func limitedDuringCI(until: Date) -> FakeGitHubAPI {
        var fake = FakeGitHubAPI()
        fake.defaultResult = [.stub(id: 100, number: 7)]
        fake.batchError = GitHubClient.ClientError.rateLimited(until: until)
        return fake
    }

    func testLimitDuringCILoadingSkipsTheRESTFallback() async throws {
        let until = Date().addingTimeInterval(300)
        let fake = limitedDuringCI(until: until)
        let store = try makeStore(api: fake)

        await store.refresh()
        await store.awaitChecksHydration()

        XCTAssertEqual(fake.recorder.batchCount, 1)
        XCTAssertEqual(fake.recorder.pullRequestCount, 0)
        XCTAssertEqual(store.rateLimitedUntil, until)
        XCTAssertEqual(store.lastErrorMessage, AuthErrorCopy.rateLimitMessage(until: until))
    }

    func testLimitDuringCILoadingKeepsTheLastKnownState() async throws {
        var fine = FakeGitHubAPI()
        fine.defaultResult = [.stub(id: 100, number: 7)]
        fine.checkRunsResult = [.stub(id: 1)]
        let store = try makeStore(api: fine)
        await store.refresh()
        await store.awaitChecksHydration()

        let limited = limitedDuringCI(until: Date().addingTimeInterval(300))
        store.makeAPI = { _, _ in limited }
        await store.refresh()
        await store.awaitChecksHydration()

        XCTAssertEqual(store.prChecks[PRCheckKey(accountID: "octocat", prID: 100)]?.status, .success)
    }

    /// Hosts without GraphQL load CI with three requests per PR, so running on into a limit there
    /// is the most expensive way to do it.
    func testLimitOnTheRESTPathStopsTheAccount() async throws {
        let until = Date().addingTimeInterval(300)
        var fake = FakeGitHubAPI()
        fake.defaultResult = SearchIssue.stubs(count: 40)
        fake.pullRequestError = GitHubClient.ClientError.rateLimited(until: until)
        let store = try makeStore(api: fake)
        store.useGraphQLBatch = false

        await store.refresh()
        await store.awaitChecksHydration()

        XCTAssertLessThanOrEqual(
            fake.recorder.pullRequestCount,
            2 * AppStore.checksConcurrency,
            "only what was already under way"
        )
        XCTAssertEqual(store.rateLimitedUntil, until)
        XCTAssertEqual(store.lastErrorMessage, AuthErrorCopy.rateLimitMessage(until: until))
    }

    func testLimitOnTheRepositoryLookupStopsTheAccount() async throws {
        let until = Date().addingTimeInterval(300)
        var fake = FakeGitHubAPI()
        fake.defaultResult = SearchIssue.stubs(count: 3)
        fake.repositoryError = GitHubClient.ClientError.rateLimited(until: until)
        let store = try makeStore(api: fake)
        store.useGraphQLBatch = false

        await store.refresh()
        await store.awaitChecksHydration()

        XCTAssertEqual(fake.recorder.pullRequestCount, 0)
        XCTAssertEqual(store.rateLimitedUntil, until)
    }

    func testLimitOnTheRESTPathKeepsTheLastKnownState() async throws {
        let key = PRCheckKey(accountID: "octocat", prID: 100)
        var fine = FakeGitHubAPI()
        fine.defaultResult = [.stub(id: 100, number: 7)]
        fine.checkRunsResult = [.stub(id: 1)]
        let store = try makeStore(api: fine)
        store.useGraphQLBatch = false
        await store.refresh()
        await store.awaitChecksHydration()
        XCTAssertEqual(store.prChecks[key]?.status, .success)

        var limited = fine
        limited.checkRunsError = GitHubClient.ClientError.rateLimited(until: Date().addingTimeInterval(300))
        store.makeAPI = { [limited] _, _ in limited }
        await store.refresh()
        await store.awaitChecksHydration()

        XCTAssertEqual(store.prChecks[key]?.status, .success)
        XCTAssertTrue(store.isRateLimited)
    }

    /// The limit belongs to one token. The other account's CI still loads.
    func testLimitOnTheRESTPathLeavesOtherAccountsAlone() async throws {
        let until = Date().addingTimeInterval(300)
        var limited = FakeGitHubAPI()
        limited.defaultResult = SearchIssue.stubs(count: 20)
        limited.pullRequestError = GitHubClient.ClientError.rateLimited(until: until)
        var fine = FakeGitHubAPI()
        fine.defaultResult = SearchIssue.stubs(count: 20)
        fine.checkRunsResult = [.stub(id: 1)]
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        let accounts = ["alice", "bob"].map {
            Account(login: $0, avatarURL: nil, kind: .oauth, apiBaseURL: url)
        }
        let store = AppStore(apiBaseURL: url, accounts: accounts, makeAPI: { [limited, fine] _, token in
            token == "alice" ? limited : fine
        })
        store.tokenForAccount = { $0.login }
        store.useGraphQLBatch = false

        await store.refresh()
        await store.awaitChecksHydration()

        XCTAssertEqual(store.prChecks.count, 20)
        XCTAssertTrue(store.prChecks.keys.allSatisfy { $0.accountID == "bob" })
        XCTAssertEqual(store.rateLimitedUntil, until)
    }

    func testAutomaticRefreshWaitsForTheLimit() async throws {
        let fake = FakeGitHubAPI()
        let store = try makeStore(api: fake)
        store.rateLimitedUntil = Date().addingTimeInterval(300)

        await store.refreshUnlessLimited()
        XCTAssertEqual(fake.recorder.searchCount, 0)

        await store.refresh() // the button
        XCTAssertEqual(fake.recorder.searchCount, SearchQuery.defaults.count)

        store.rateLimitedUntil = Date().addingTimeInterval(-1)
        await store.refreshUnlessLimited()
        XCTAssertEqual(fake.recorder.searchCount, 2 * SearchQuery.defaults.count)
    }

    func testOpeningTheMenuRefreshesUnlessTheListsAreFresh() async throws {
        let fake = FakeGitHubAPI()
        let store = try makeStore(api: fake)
        let onePoll = SearchQuery.defaults.count
        await store.refreshForOpenedMenu()
        XCTAssertEqual(fake.recorder.searchCount, onePoll)

        await store.refreshForOpenedMenu() // closed and opened again right away
        XCTAssertEqual(fake.recorder.searchCount, onePoll)

        await store.refreshForOpenedMenu(now: Date().addingTimeInterval(AppStore.menuFreshness + 1))
        XCTAssertEqual(fake.recorder.searchCount, 2 * onePoll)

        store.rateLimitedUntil = Date().addingTimeInterval(300)
        await store.refreshForOpenedMenu(now: Date().addingTimeInterval(120))
        XCTAssertEqual(fake.recorder.searchCount, 2 * onePoll, "GitHub asked us to hold off")
    }

    func testOpeningTheMenuTriesAgainAfterAFailedLoad() async throws {
        var fake = FakeGitHubAPI()
        fake.error = GitHubClient.ClientError.http(502)
        let store = try makeStore(api: fake)
        await store.refreshForOpenedMenu()
        let failedPoll = fake.recorder.searchCount
        await store.refreshForOpenedMenu()
        XCTAssertEqual(fake.recorder.searchCount, 2 * failedPoll)
    }

    /// The wave runs into the limit after `refresh()` has returned and the loop has gone to sleep
    /// for a minute. Waking up it has to notice, instead of polling into the limit.
    func testPollLoopHonoursALimitFoundWhileItSlept() async throws {
        let fake = limitedDuringCI(until: Date().addingTimeInterval(300))
        let store = try makeStore(api: fake)
        let naps = NapLog()
        store.sleep = { duration in
            await store.awaitChecksHydration()
            if naps.record(duration) == 2 { await store.stopPolling() }
        }

        store.pollInterval = PollInterval.m1.rawValue
        await store.pollTask?.value

        XCTAssertEqual(fake.recorder.searchCount, SearchQuery.defaults.count, "one poll, then only waiting")
        XCTAssertEqual(naps.seconds.first ?? 0, 60, accuracy: 1)
        XCTAssertEqual(naps.seconds.last ?? 0, 300, accuracy: 5)
    }
}

private final class NapLog: @unchecked Sendable {
    private let lock = NSLock()
    private var durations: [Duration] = []

    var seconds: [Double] {
        lock.withLock { durations.map { Double($0.components.seconds) } }
    }

    /// Returns how many naps there have been, this one included.
    func record(_ duration: Duration) -> Int {
        lock.withLock {
            durations.append(duration)
            return durations.count
        }
    }
}
