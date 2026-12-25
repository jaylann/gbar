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
