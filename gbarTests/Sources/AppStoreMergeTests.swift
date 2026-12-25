import XCTest
@testable import gbar

/// Merging only ever applies to the commit the user was shown.
@MainActor
final class AppStoreMergeTests: XCTestCase {
    private func makeStore(api: FakeGitHubAPI) throws -> AppStore {
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        let account = Account(login: "octocat", avatarURL: nil, kind: .oauth, apiBaseURL: url)
        return AppStore(apiBaseURL: url, accounts: [account], makeAPI: { [api] _, _ in api })
    }

    private func loadedStore(_ fake: FakeGitHubAPI) async throws -> (AppStore, AccountItem) {
        let store = try makeStore(api: fake)
        await store.refresh()
        await store.awaitChecksHydration()
        return try (store, XCTUnwrap(store.prSections.first?.items.first))
    }

    func testMergePinsTheHydratedHead() async throws {
        var fake = FakeGitHubAPI()
        fake.defaultResult = [SearchIssue.stub(id: 1, number: 7)]
        fake.pullRequestResult = .stub(number: 7, headSHA: "deadbeef")
        let (store, item) = try await loadedStore(fake)

        await store.merge(item, method: .merge)

        XCTAssertEqual(fake.recorder.merges.map(\.sha), ["deadbeef"])
    }

    /// Before hydration there is no commit to pin to, and the merge still has to work.
    func testMergeWithoutAKnownHeadSendsNoCommit() async throws {
        let fake = FakeGitHubAPI()
        let store = try makeStore(api: fake)
        let account = try XCTUnwrap(store.accounts.first)

        await store.merge(AccountItem(account: account, issue: .stub(id: 1, number: 7)), method: .merge)

        XCTAssertEqual(fake.recorder.merges, [.init(repo: "octo/repo", number: 7, method: .merge, sha: nil)])
    }

    // MARK: - A gate without its commit

    /// One failed detail request leaves the Merge button where it was, so it must also leave the
    /// commit the button is about.
    func testMergeStaysPinnedAfterAFailedDetailFetch() async throws {
        var fake = FakeGitHubAPI()
        fake.defaultResult = [SearchIssue.stub(id: 1, number: 7)]
        fake.pullRequestResult = .stub(number: 7, headSHA: "deadbeef")
        let (store, item) = try await loadedStore(fake)

        var failing = fake
        failing.batchError = GitHubClient.ClientError.http(502)
        failing.pullRequestError = GitHubClient.ClientError.http(502)
        store.makeAPI = { [failing] _, _ in failing }
        await store.refresh()
        await store.awaitChecksHydration()
        XCTAssertEqual(store.gate(for: item)?.mergeable, true)

        await store.merge(item, method: .merge)

        XCTAssertEqual(fake.recorder.merges.map(\.sha), ["deadbeef"])
    }

    /// The commit that is kept says nothing about whether the PR has changed: the next poll reads
    /// all of it again.
    func testFailedDetailFetchIsRetriedInFull() async throws {
        var fake = FakeGitHubAPI()
        fake.defaultResult = [SearchIssue.stub(id: 1, number: 7, updatedAt: Date(timeIntervalSince1970: 1_700_000_000))]
        fake.pullRequestResult = .stub(number: 7, headSHA: "deadbeef", mergeableState: "blocked")
        let store = try makeStore(api: fake)
        store.useGraphQLBatch = false
        func poll(_ api: FakeGitHubAPI) async {
            store.makeAPI = { _, _ in api }
            await store.refresh()
            await store.awaitChecksHydration()
        }
        await poll(fake)
        await poll(fake)
        XCTAssertEqual(fake.recorder.pullRequestCount, 1, "unchanged, so only its checks were read again")

        // Something about the PR changed, and reading it failed.
        var failing = fake
        failing.defaultResult = [SearchIssue.stub(
            id: 1,
            number: 7,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_900)
        )]
        failing.pullRequestError = GitHubClient.ClientError.http(502)
        await poll(failing)
        failing.pullRequestError = nil
        await poll(failing)

        XCTAssertEqual(fake.recorder.pullRequestCount, 3)
    }

    /// Without an update time a PR is never skipped as unchanged, but its commit is known.
    func testMergeIsPinnedWithoutAnUpdateTime() async throws {
        let json = """
        {"id": 1, "number": 7, "title": "x", "html_url": "https://github.com/octo/repo/pull/7", "state": "open",
         "created_at": "2026-01-01T00:00:00Z", "repository_url": "https://api.github.com/repos/octo/repo",
         "pull_request": {"html_url": null, "merged_at": null}}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var fake = FakeGitHubAPI()
        fake.defaultResult = try [decoder.decode(SearchIssue.self, from: Data(json.utf8))]
        fake.pullRequestResult = .stub(number: 7, headSHA: "deadbeef")
        let (store, item) = try await loadedStore(fake)

        await store.merge(item, method: .merge)

        XCTAssertEqual(fake.recorder.merges.map(\.sha), ["deadbeef"])
    }

    /// Hydration failed, but the refetch after an approval worked. Its gate is what offers Merge, so
    /// its commit is the one to merge.
    func testMergeAfterAnApprovalIsPinnedToWhatItRead() async throws {
        var fake = FakeGitHubAPI()
        fake.defaultResult = [SearchIssue.stub(id: 1, number: 7)]
        fake.pullRequestResult = .stub(number: 7, headSHA: "deadbeef")
        var failing = fake
        failing.batchError = GitHubClient.ClientError.http(502)
        failing.pullRequestError = GitHubClient.ClientError.http(502)
        let (store, item) = try await loadedStore(failing)
        store.makeAPI = { [fake] _, _ in fake }

        await store.approve(item)
        await store.merge(item, method: .merge)

        XCTAssertEqual(fake.recorder.merges.map(\.sha), ["deadbeef"])
    }

    /// The same while a wave is under way that then has nothing to say about the PR.
    func testPinFromAnApprovalSurvivesAWaveThatFails() async throws {
        var fake = FakeGitHubAPI()
        fake.defaultResult = [SearchIssue.stub(id: 1, number: 7)]
        fake.pullRequestResult = .stub(number: 7, headSHA: "deadbeef")
        let store = try makeStore(api: fake)
        store.useGraphQLBatch = false
        let account = try XCTUnwrap(store.accounts.first)
        let item = AccountItem(account: account, issue: .stub(id: 1, number: 7))
        var failing = fake
        failing.pullRequestError = GitHubClient.ClientError.http(502)
        failing.duringPullRequest = { [fake] in _ = await store.refreshPRState(for: item, using: fake) }
        store.makeAPI = { [failing] _, _ in failing }
        await store.refresh()
        await store.awaitChecksHydration()

        await store.merge(item, method: .merge)

        XCTAssertEqual(fake.recorder.merges.map(\.sha), ["deadbeef"])
    }

    func testMergeConflictSaysTheHeadMoved() async throws {
        var fake = FakeGitHubAPI()
        fake.defaultResult = [SearchIssue.stub(id: 1, number: 7)]
        fake.actionError = GitHubClient.ClientError.http(409)
        let (store, item) = try await loadedStore(fake)

        await store.merge(item, method: .merge)

        let message = try XCTUnwrap(store.lastErrorMessage)
        XCTAssertTrue(message.contains("octo/repo #7"), message)
        XCTAssertTrue(message.contains("new commits"), message)
        XCTAssertTrue(store.sections.contains { $0.items.contains { $0.id == item.id } }, "the row stays")
    }
}
