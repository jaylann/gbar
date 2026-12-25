import XCTest
@testable import gbar

/// The account id is the login, so the same login on another host takes the old one's place. It is
/// somebody else all the same: whatever is left of the old account would be acted on with the new
/// one's token, against the old host.
@MainActor
final class AppStoreReplacedAccountTests: XCTestCase {
    private let github = "https://api.github.com"
    private let enterprise = "https://ghe.example.com/api/v3"

    private func thread(_ id: String, at hour: Int) -> GitHubNotification {
        .stub(id: id, updatedAt: String(format: "2026-03-01T%02d:00:00Z", hour))
    }

    /// "octocat" on `host`, with a bit of everything loaded.
    private func loadedStore(host: String) async throws -> (AppStore, SpyNotifier) {
        let url = try XCTUnwrap(URL(string: host))
        let account = Account(login: "octocat", avatarURL: nil, kind: .oauth, apiBaseURL: url)
        var fake = FakeGitHubAPI()
        fake.defaultResult = [.stub(id: 1, number: 1)]
        fake.hidesOrganizations = true
        fake.notificationsResult = [thread("1", at: 9)]
        fake.checkRunsResult = [.stub(id: 1)]
        fake.starredResult = ["octo/repo"]
        fake.workflowRunsResult = [.stub(id: 1)]
        fake.releasesResult = [.stub(id: 1)]
        let store = AppStore(apiBaseURL: url, accounts: [account], makeAPI: { [fake] _, _ in fake })
        store.useFakeAuth(vault: TokenVault())
        store.tokenForAccount = { _ in "token" }
        store.watchlist = ["octo/repo"]
        let spy = SpyNotifier()
        store.notifier = spy
        await store.refresh()
        await store.awaitChecksHydration()
        await store.awaitRepoFeedsHydration()
        XCTAssertFalse(store.prChecks.isEmpty)
        XCTAssertFalse(store.actionRuns.isEmpty)
        return (store, spy)
    }

    private func add(_ host: String, to store: AppStore) async throws {
        try await store.addAccount(
            token: "new-token",
            kind: .personalAccessToken,
            apiBaseURL: XCTUnwrap(URL(string: host))
        )
    }

    /// A view can hold on to a row for a moment longer, an open approval comment for example. Acting
    /// on it must not send the new account's token to the old host.
    func testAnActionOnAnOldRowSendsNothing() async throws {
        let (store, _) = try await loadedStore(host: github)
        let row = try XCTUnwrap(store.prSections.first?.items.first)
        let thread = try XCTUnwrap(store.visibleNotifications.first)
        store.makeAPI = { _, _ in FakeGitHubAPI() }
        try await add(enterprise, to: store)
        await store.awaitChecksHydration()

        store.makeAPI = { url, _ in
            XCTFail("a client for \(url)")
            return FakeGitHubAPI()
        }
        let approved = await store.approve(row)
        let merged = await store.merge(row, method: .squash)
        await store.markRead(thread)

        XCTAssertFalse(approved)
        XCTAssertFalse(merged)
        XCTAssertFalse(store.sessionExpired, "nothing is wrong with the new account")
    }

    /// Looks while the new account's first load is still under way, which can take a while.
    func testOldHostsDataIsGoneAtOnce() async throws {
        let (store, _) = try await loadedStore(host: github)
        let poll = Task { _ = try? await Task.sleep(for: .seconds(60)) }
        store.mergeReadinessTask = poll
        let seen = LeftoverLog()
        var next = FakeGitHubAPI()
        next.duringSearch = { await seen.look(into: store) }
        store.makeAPI = { [next] _, _ in next }

        try await add(enterprise, to: store)

        XCTAssertEqual(seen.leftovers, [])
        XCTAssertTrue(poll.isCancelled, "it holds a client of the old host")
        XCTAssertEqual(store.accounts.map(\.apiBaseURL.absoluteString), [enterprise])
    }

    func testFirstLoadOnTheNewHostIsSilent() async throws {
        let (store, spy) = try await loadedStore(host: github)
        var next = FakeGitHubAPI()
        next.defaultResult = [.stub(id: 2, number: 2)]
        next.notificationsResult = [thread("2", at: 12)]
        store.makeAPI = { [next] _, _ in next }

        try await add(enterprise, to: store)

        XCTAssertEqual(spy.posts, [])
        XCTAssertEqual(Set(store.sections.flatMap(\.items).map(\.issue.id)), [2])
    }

    /// Signing in again on the same host is the same account. Its rows stay up meanwhile.
    func testSameHostKeepsEverything() async throws {
        let (store, _) = try await loadedStore(host: github)
        let before = LeftoverLog()
        before.look(into: store)
        XCTAssertEqual(before.leftovers?.count, 13)
        let seen = LeftoverLog()
        var next = FakeGitHubAPI()
        next.duringSearch = { await seen.look(into: store) }
        store.makeAPI = { [next] _, _ in next }

        try await add(github, to: store)

        XCTAssertEqual(seen.leftovers, before.leftovers)
    }

    /// The token of an app version with a single account can turn out to be the same login as well.
    func testMigratedTokenOfAnotherHostStartsEmptyToo() async throws {
        let (store, spy) = try await loadedStore(host: enterprise)
        store.apiBaseURL = try XCTUnwrap(URL(string: github))
        store.pendingLegacyTokenForTests = "legacy"
        let seen = LeftoverLog()
        var next = FakeGitHubAPI()
        next.defaultResult = [.stub(id: 2, number: 2)]
        next.notificationsResult = [thread("2", at: 12)]
        next.duringSearch = { await seen.look(into: store) }
        store.makeAPI = { [next] _, _ in next }

        await store.refresh()

        XCTAssertEqual(store.accounts.map(\.apiBaseURL.absoluteString), [github])
        XCTAssertEqual(seen.leftovers, [])
        XCTAssertEqual(spy.posts, [])
    }
}

/// What the first look into the store found; later ones don't count.
@MainActor
private final class LeftoverLog {
    private(set) var leftovers: [String]?

    func look(into store: AppStore) {
        guard leftovers == nil else { return }
        let kept: [(String, Bool)] = [
            ("rows", store.sections.contains { !$0.items.isEmpty }),
            ("threads", !store.notifications.isEmpty),
            ("checks", !store.prChecks.isEmpty),
            ("gates", !store.prGates.isEmpty),
            ("commits", !store.prHydrationMark.isEmpty),
            ("permissions", !store.repoMergeInfo.isEmpty),
            ("stars", !store.starredByAccount.isEmpty),
            ("runs", !store.actionRuns.isEmpty),
            ("releases", !store.releases.isEmpty),
            ("inbox time", !store.inboxFetchedAt.isEmpty),
            ("sso", !store.ssoLimitedAccounts.isEmpty),
            ("section baselines", !store.sectionBaselines.isEmpty),
            ("ci baselines", !store.checkBaselines.isEmpty),
        ]
        leftovers = kept.filter(\.1).map(\.0)
    }
}
