import XCTest
@testable import gbar

/// A token that may not read the inbox, and what "Mark all read" covers.
@MainActor
final class AppStoreInboxTests: XCTestCase {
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

    // MARK: - Refused inbox

    /// A fine-grained token gets a 403 from `/notifications` on every poll. That is a fact about the
    /// token, not a failed refresh: no banner, no back-off, and CI still loads.
    func testRefusedInboxIsNotAGlobalError() async throws {
        var fake = FakeGitHubAPI()
        fake.defaultResult = [SearchIssue.stub(id: 1, number: 7)]
        fake.checkRunsResult = [.stub(id: 1)]
        fake.notificationsError = GitHubClient.ClientError.http(403)
        let store = try makeStore(api: fake)

        await store.refresh()
        await store.awaitChecksHydration()

        XCTAssertNil(store.lastErrorMessage)
        XCTAssertNil(store.rateLimitedUntil)
        XCTAssertFalse(store.sessionExpired)
        XCTAssertEqual(store.inaccessibleInboxAccounts.map(\.login), ["octocat"])
        XCTAssertFalse(store.prChecks.isEmpty)
    }

    /// Any other inbox failure is still a failure, and says nothing about the token.
    func testFailedInboxIsNotReportedAsRefused() async throws {
        var fake = FakeGitHubAPI()
        fake.notificationsError = GitHubClient.ClientError.http(502)
        let store = try makeStore(api: fake)

        await store.refresh()

        XCTAssertTrue(store.inaccessibleInboxAccounts.isEmpty)
        XCTAssertNotNil(store.lastErrorMessage)
    }

    func testRefusedInboxClearsOnceTheTokenCanRead() async throws {
        var fake = FakeGitHubAPI()
        fake.notificationsError = GitHubClient.ClientError.http(403)
        let store = try makeStore(api: fake)
        await store.refresh()
        XCTAssertEqual(store.inaccessibleInboxAccounts.count, 1)

        store.makeAPI = { _, _ in FakeGitHubAPI() }
        await store.refresh()

        XCTAssertTrue(store.inaccessibleInboxAccounts.isEmpty)
    }

    func testRefusedInboxFollowsTheAccountFilter() async throws {
        let alice = try makeAccount("alice")
        let bob = try makeAccount("bob", host: "https://ghe.example.com/api/v3")
        let fine = FakeGitHubAPI()
        let refused = FakeGitHubAPI(notificationsError: GitHubClient.ClientError.http(403))
        let store = try makeStore(api: fine, accounts: [alice, bob])
        store.makeAPI = { url, _ in url == bob.apiBaseURL ? refused : fine }
        await store.refresh()

        XCTAssertEqual(store.inaccessibleInboxAccounts.map(\.login), ["bob"])
        XCTAssertFalse(store.isInboxInaccessible, "alice's inbox is still there")
        XCTAssertTrue(try XCTUnwrap(store.inboxAccessMessage).contains("bob"))
        store.accountFilter = bob.id
        XCTAssertTrue(store.isInboxInaccessible)
        store.accountFilter = alice.id
        XCTAssertTrue(store.inaccessibleInboxAccounts.isEmpty)
        XCTAssertFalse(store.isInboxInaccessible)
        XCTAssertNil(store.inboxAccessMessage)
        store.accountFilter = nil
        store.removeAccount(id: bob.id)
        XCTAssertTrue(store.inaccessibleInboxAccounts.isEmpty)
    }

    // MARK: - Mark all read

    /// The cut-off is when the inbox shown was requested, not when the button was pressed: whatever
    /// arrived in between has never been on screen.
    func testMarkAllReadCutsOffAtTheLastFetch() async throws {
        var fake = FakeGitHubAPI()
        fake.notificationsResult = [.stub(id: "1")]
        let store = try makeStore(api: fake)
        let before = Date()
        await store.refresh()
        let after = Date()
        try await Task.sleep(for: .milliseconds(20))

        await store.markAllRead()

        let sent = try XCTUnwrap(fake.recorder.markAllDates.first)
        XCTAssertGreaterThanOrEqual(sent, before)
        XCTAssertLessThanOrEqual(sent, after)
    }

    /// A later failed fetch showed nothing new, so it must not move the cut-off.
    func testFailedFetchDoesNotMoveTheCutOff() async throws {
        var fake = FakeGitHubAPI()
        fake.notificationsResult = [.stub(id: "1")]
        let store = try makeStore(api: fake)
        await store.refresh()
        let fetchedAt = store.inboxFetchedAt["octocat"]
        XCTAssertNotNil(fetchedAt)

        store.makeAPI = { _, _ in FakeGitHubAPI(notificationsError: GitHubClient.ClientError.http(502)) }
        await store.refresh()

        XCTAssertEqual(store.inboxFetchedAt["octocat"], fetchedAt)
    }
}
