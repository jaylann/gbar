import XCTest
@testable import gbar

/// Watched repos seen through several accounts: what counts as the same row, and which repos are
/// not followed at all.
@MainActor
final class AppStoreWatchlistTests: XCTestCase {
    private let github = "https://api.github.com"
    private let enterprise = "https://ghe.example.com/api/v3"

    private func makeAccount(_ login: String, host: String) throws -> Account {
        try Account(login: login, avatarURL: nil, kind: .oauth, apiBaseURL: XCTUnwrap(URL(string: host)))
    }

    /// Two accounts, `alice` first, whose token names them so each can get its own client.
    private func makeStore(
        bobsHost: String = "https://api.github.com",
        alice: FakeGitHubAPI,
        bob: FakeGitHubAPI
    ) throws
    -> AppStore {
        let accounts = try [makeAccount("alice", host: github), makeAccount("bob", host: bobsHost)]
        let store = AppStore(apiBaseURL: accounts[0].apiBaseURL, accounts: accounts, makeAPI: { _, token in
            token == "bob" ? bob : alice
        })
        store.tokenForAccount = { $0.login }
        return store
    }

    private func load(_ store: AppStore) async {
        await store.refresh()
        await store.awaitRepoFeedsHydration()
    }

    private func feeds(runs: [WorkflowRun] = [], releases: [Release] = []) -> FakeGitHubAPI {
        FakeGitHubAPI(workflowRunsResult: runs, releasesResult: releases)
    }

    // MARK: - Duplicates

    func testSharedRunsAndReleasesShowOnce() async throws {
        let shared = feeds(runs: [.stub(id: 1, conclusion: "failure")], releases: [.stub(id: 10)])
        let store = try makeStore(alice: shared, bob: shared)
        store.watchlist = ["octo/repo"]

        await load(store)

        XCTAssertEqual(store.visibleActionRuns.map(\.id), ["alice#octo/repo#1"])
        XCTAssertEqual(store.visibleReleases.map(\.id), ["alice#octo/repo#10"])
        XCTAssertEqual(store.actionRunsAttentionCount, 1)
    }

    /// Only the second account sees the private repo, so its row is the one to show.
    func testRowOnlyTheSecondAccountHasStays() async throws {
        let store = try makeStore(
            alice: feeds(runs: [.stub(id: 1)]),
            bob: feeds(runs: [.stub(id: 1), .stub(id: 2)])
        )
        store.watchlist = ["octo/repo"]

        await load(store)

        XCTAssertEqual(Set(store.visibleActionRuns.map(\.id)), ["alice#octo/repo#1", "bob#octo/repo#2"])
    }

    func testAccountFilterShowsThatAccountsOwnRow() async throws {
        let shared = feeds(runs: [.stub(id: 1)], releases: [.stub(id: 10)])
        let store = try makeStore(alice: shared, bob: shared)
        store.watchlist = ["octo/repo"]
        await load(store)

        store.accountFilter = "bob"

        XCTAssertEqual(store.visibleActionRuns.map(\.id), ["bob#octo/repo#1"])
        XCTAssertEqual(store.visibleReleases.map(\.id), ["bob#octo/repo#10"])
    }

    /// Ids are per host, so the same number on an Enterprise server is another run.
    func testSameIDOnAnotherHostIsAnotherRow() async throws {
        let shared = feeds(runs: [.stub(id: 1)])
        let store = try makeStore(bobsHost: enterprise, alice: shared, bob: shared)
        store.watchlist = ["octo/repo"]

        await load(store)

        XCTAssertEqual(store.visibleActionRuns.count, 2)
    }

    /// One row now stands for both accounts, so either one's star has to count for it.
    func testStarOfTheOtherAccountCountsForASharedRow() async throws {
        let plain = feeds(runs: [.stub(id: 1)], releases: [.stub(id: 10)])
        var starring = plain
        starring.starredResult = ["octo/repo"]
        let store = try makeStore(alice: plain, bob: starring)
        store.watchlist = ["octo/repo"]

        await load(store)

        XCTAssertTrue(try store.isStarred(XCTUnwrap(store.visibleActionRuns.first)))
        XCTAssertTrue(try store.isStarred(XCTUnwrap(store.visibleReleases.first)))
        store.accountFilter = "alice"
        XCTAssertFalse(try store.isStarred(XCTUnwrap(store.visibleActionRuns.first)))
    }

    // MARK: - Cap

    /// With two accounts the cap used to cut the list after twelve repos.
    func testCapCountsReposNotAccounts() throws {
        let fake = FakeGitHubAPI()
        let store = try makeStore(alice: fake, bob: fake)
        store.watchlist = (0..<30).map { "octo/repo\($0)" }

        let refs = store.watchedRepoRefs(apis: ["alice": fake, "bob": fake])

        XCTAssertEqual(Set(refs.map(\.slug)).count, AppStore.reposScanCap)
        XCTAssertEqual(refs.count, 2 * AppStore.reposScanCap)
    }

    func testReposBeyondTheCapAreFlagged() throws {
        let fake = FakeGitHubAPI()
        let store = try makeStore(alice: fake, bob: fake)
        // A repeated entry and a malformed one take no place away from a repo that is asked for.
        store.watchlist = ["octo/repo0", "octo/REPO0", "nonsense"] + (1..<30).map { "octo/repo\($0)" }

        XCTAssertEqual(store.followedRepos.count, AppStore.reposScanCap)
        XCTAssertNil(store.watchRepoIssue("octo/REPO0"))
        XCTAssertNil(store.watchRepoIssue("octo/repo\(AppStore.reposScanCap - 1)"))
        XCTAssertEqual(store.watchRepoIssue("octo/repo\(AppStore.reposScanCap)"), .overCap)
        XCTAssertNil(store.watchRepoIssue("nonsense"), "the pane has its own words for that")
    }

    /// The tabs' length limit counts what is on screen, so duplicates and rows of a filtered-out
    /// account take nothing away from it.
    func testDisplayCapAppliesToTheRowsShown() async throws {
        let runs = (0..<AppStore.actionRunsDisplayCap + 5).map { WorkflowRun.stub(id: $0) }
        let store = try makeStore(alice: feeds(runs: runs), bob: feeds(runs: runs))
        store.watchlist = ["octo/repo"]

        await load(store)

        XCTAssertEqual(store.visibleActionRuns.count, AppStore.actionRunsDisplayCap)
        store.accountFilter = "bob"
        XCTAssertEqual(store.visibleActionRuns.count, AppStore.actionRunsDisplayCap)
    }

    // MARK: - Repos nobody can find

    private func refusing(_ status: Int) -> FakeGitHubAPI {
        FakeGitHubAPI(feedErrorsByRepo: ["octo/typo": GitHubClient.ClientError.http(status)])
    }

    func testRepoNobodyFindsIsFlagged() async throws {
        let store = try makeStore(alice: refusing(404), bob: refusing(404))
        store.watchlist = ["octo/Typo", "octo/typo", "octo/quiet"]
        store.watchlist.removeFirst()

        await load(store)

        XCTAssertEqual(store.watchRepoIssue("octo/typo"), .notFound)
        XCTAssertNil(store.watchRepoIssue("octo/quiet"), "no runs and no releases is not missing")
    }

    func testRepoOneAccountCanSeeIsFine() async throws {
        let store = try makeStore(alice: refusing(404), bob: FakeGitHubAPI())
        store.watchlist = ["octo/typo"]

        await load(store)

        XCTAssertNil(store.watchRepoIssue("octo/typo"))
    }

    /// 403 says that the repo is there, 502 says nothing at all.
    func testOnlyA404CountsAsNotFound() async throws {
        for status in [403, 502] {
            let store = try makeStore(alice: refusing(404), bob: refusing(status))
            store.watchlist = ["octo/typo"]

            await load(store)

            XCTAssertNil(store.watchRepoIssue("octo/typo"), "status \(status)")
        }
    }

    /// The account that is missing right now may be the one that can see the repo.
    func testNoVerdictWhileAnAccountCannotBeAsked() async throws {
        let store = try makeStore(alice: refusing(404), bob: refusing(404))
        store.watchlist = ["octo/typo"]
        await load(store)
        XCTAssertEqual(store.watchRepoIssue("octo/typo"), .notFound)

        store.markSessionExpired(accountID: "bob")
        XCTAssertNil(store.watchRepoIssue("octo/typo"))

        let alice = refusing(404)
        for error in [URLError(.timedOut) as Error, GitHubClient.ClientError.http(401)] {
            let bob = FakeGitHubAPI(error: error)
            store.makeAPI = { _, token in token == "bob" ? bob : alice }
            await load(store)
            XCTAssertNil(store.watchRepoIssue("octo/typo"))
        }
    }

    // MARK: - Repos an account can't see

    /// What the poll loop and opening the menu do, as opposed to the refresh button.
    private func loadAutomatically(_ store: AppStore) async {
        await store.refreshUnlessLimited()
        await store.awaitRepoFeedsHydration()
    }

    /// Runs and releases cost a request each, for every repo and every account, every minute.
    func testRefusedRepoIsNotAskedForOnEveryPoll() async throws {
        for status in [404, 403] {
            let alice = feeds(runs: [.stub(id: 1)])
            let bob = refusing(status)
            let store = try makeStore(alice: alice, bob: bob)
            store.watchlist = ["octo/typo"]

            for _ in 0..<3 {
                await loadAutomatically(store)
            }

            XCTAssertEqual(bob.recorder.feedRepos.count, 2, "status \(status)")
            XCTAssertEqual(alice.recorder.feedRepos.count, 6)
            XCTAssertEqual(store.visibleActionRuns.count, 1)
        }
    }

    func testMissingRepoStaysFlaggedWithoutAsking() async throws {
        let store = try makeStore(alice: refusing(404), bob: refusing(404))
        store.watchlist = ["octo/typo", "octo/repo"]

        for _ in 0..<3 {
            await loadAutomatically(store)
            XCTAssertEqual(store.watchRepoIssue("octo/typo"), .notFound)
            XCTAssertNil(store.watchRepoIssue("octo/repo"))
        }
    }

    /// Access can also be granted without anybody touching gbar.
    func testRefusalExpiresAfterAnHour() async throws {
        let bob = refusing(404)
        let store = try makeStore(alice: refusing(404), bob: bob)
        store.watchlist = ["octo/typo"]
        await loadAutomatically(store)
        let refusals = store.repoRefusals
        XCTAssertEqual(refusals.count, 2)
        for refusal in refusals.values {
            XCTAssertEqual(refusal.askAgainAt.timeIntervalSinceNow, 3600, accuracy: 5)
        }

        store.repoRefusals = refusals.mapValues { .init(isNotFound: $0.isNotFound, askAgainAt: Date()) }
        store.makeAPI = { _, token in
            token == "bob" ? bob : FakeGitHubAPI(workflowRunsResult: [.stub(id: 1)])
        }
        await loadAutomatically(store)

        XCTAssertEqual(bob.recorder.feedRepos.count, 4)
        XCTAssertEqual(store.visibleActionRuns.count, 1)
        XCTAssertNil(store.watchRepoIssue("octo/typo"), "alice can see it now")
    }

    func testRefreshButtonAsksForARefusedRepoAgain() async throws {
        let bob = refusing(404)
        let store = try makeStore(alice: feeds(), bob: bob)
        store.watchlist = ["octo/typo"]
        await loadAutomatically(store)

        await load(store)

        XCTAssertEqual(bob.recorder.feedRepos.count, 4)
    }

    /// Taking a repo out and putting it back in is how to say "look again".
    func testAddingARepoAgainAsksForItAgain() async throws {
        let bob = refusing(404)
        let store = try makeStore(alice: feeds(), bob: bob)
        store.watchlist = ["octo/typo"]
        await loadAutomatically(store)

        store.deleteWatchRepo(at: [0])
        store.addWatchRepo("Octo/Typo")
        store.deleteWatchRepo(at: [0])
        store.addWatchRepo("octo/typo")
        await loadAutomatically(store)

        XCTAssertEqual(bob.recorder.feedRepos.count, 4)
    }

    /// A token may read releases but not Actions. That repo is no lost cause.
    func testHalfRefusedRepoIsStillAskedFor() async throws {
        var bob = feeds(releases: [.stub(id: 10)])
        bob.workflowRunsError = GitHubClient.ClientError.http(403)
        let store = try makeStore(alice: feeds(), bob: bob)
        store.watchlist = ["octo/repo"]

        await loadAutomatically(store)
        await loadAutomatically(store)

        XCTAssertEqual(bob.recorder.feedRepos.count, 4)
        XCTAssertEqual(store.visibleReleases.count, 1)
    }

    /// The poll loop calls `refresh()` itself. It must not pass for the button.
    func testPollLoopLeavesRefusedReposAlone() async throws {
        let bob = refusing(404)
        let store = try makeStore(alice: feeds(), bob: bob)
        store.watchlist = ["octo/typo"]
        store.sleep = { _ in
            await store.awaitRepoFeedsHydration()
            if bob.recorder.searchCount >= 3 * SearchQuery.defaults.count { await store.stopPolling() }
        }

        store.pollInterval = PollInterval.m1.rawValue
        await store.pollTask?.value

        XCTAssertEqual(bob.recorder.feedRepos.count, 2)
    }
}
