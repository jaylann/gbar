import XCTest
@testable import gbar

/// Which inbox threads are announced: what happened since the last look, and nothing else.
@MainActor
final class AppStoreInboxBannerTests: XCTestCase {
    private func makeAccount(_ login: String, host: String = "https://api.github.com") throws -> Account {
        try Account(login: login, avatarURL: nil, kind: .oauth, apiBaseURL: XCTUnwrap(URL(string: host)))
    }

    /// A thread last touched at `hour` o'clock on one and the same day.
    private func thread(_ id: String, at hour: Int) -> GitHubNotification {
        .stub(id: id, title: "Thread \(id)", updatedAt: String(format: "2026-03-01T%02d:00:00Z", hour))
    }

    /// A store that has already looked at `inbox` once.
    private func seededStore(_ inbox: [GitHubNotification]) async throws -> (AppStore, SpyNotifier) {
        let account = try makeAccount("octocat")
        let store = AppStore(apiBaseURL: account.apiBaseURL, accounts: [account], makeAPI: { _, _ in FakeGitHubAPI() })
        let spy = SpyNotifier()
        store.notifier = spy
        await poll(store, inbox)
        XCTAssertTrue(spy.posts.isEmpty, "the first look is silent")
        return (store, spy)
    }

    private func poll(_ store: AppStore, _ inbox: [GitHubNotification]) async {
        store.makeAPI = { _, _ in FakeGitHubAPI(notificationsResult: inbox) }
        await store.refresh()
    }

    private func pollFailing(_ store: AppStore, status: Int) async {
        store.makeAPI = { _, _ in FakeGitHubAPI(notificationsError: GitHubClient.ClientError.http(status)) }
        await store.refresh()
    }

    // MARK: - What counts as new

    /// Reading one thread moves an older one onto the last page. It isn't news.
    func testThreadThatIsMerelyPagedInStaysQuiet() async throws {
        let (store, spy) = try await seededStore([thread("a", at: 10), thread("b", at: 9)])

        await poll(store, [thread("b", at: 9), thread("months-old", at: 1)])

        XCTAssertEqual(spy.posts, [])
    }

    func testThreadNewerThanTheLastLookIsAnnounced() async throws {
        let (store, spy) = try await seededStore([thread("a", at: 10)])

        await poll(store, [thread("b", at: 11), thread("a", at: 10)])

        XCTAssertEqual(spy.posts.map(\.body), ["Thread b"])
    }

    /// The reply lands before the next poll, so no poll ever saw the thread as read.
    func testReplyAfterMarkingReadIsAnnounced() async throws {
        let (store, spy) = try await seededStore([thread("a", at: 10)])
        try await store.markRead(XCTUnwrap(store.notifications.first))

        await poll(store, [thread("a", at: 11)])

        XCTAssertEqual(spy.posts.map(\.body), ["Thread a"])
    }

    func testReplyAfterMarkingAllReadIsAnnounced() async throws {
        let (store, spy) = try await seededStore([thread("a", at: 10), thread("b", at: 9)])
        await store.markAllRead()

        await poll(store, [thread("b", at: 11)])

        XCTAssertEqual(spy.posts.map(\.body), ["Thread b"])
    }

    func testFirstThreadInAnEmptyInboxIsAnnounced() async throws {
        let (store, spy) = try await seededStore([])

        await poll(store, [thread("a", at: 10)])

        XCTAssertEqual(spy.posts.map(\.body), ["Thread a"])
    }

    // MARK: - Threads that stay unread

    /// Thread "a", last touched at `hour`, with `comment` as its latest.
    private func discussed(at hour: Int, comment: Int) -> GitHubNotification {
        .stub(
            id: "a",
            title: "Thread a",
            latestCommentURL: "https://api.github.com/repos/octo/repo/issues/comments/\(comment)",
            updatedAt: String(format: "2026-03-01T%02d:00:00Z", hour)
        )
    }

    /// Bots keep one comment up to date: a deploy's progress, the coverage. Each edit moves the
    /// thread's `updated_at`.
    func testCommentABotKeepsEditingIsAnnouncedOnce() async throws {
        let (store, spy) = try await seededStore([])

        for hour in 10...13 {
            await poll(store, [discussed(at: hour, comment: 1)])
        }

        XCTAssertEqual(spy.posts.map(\.body), ["Thread a"])
    }

    func testEditInAThreadThatWasThereBeforeStaysQuiet() async throws {
        let (store, spy) = try await seededStore([discussed(at: 10, comment: 1)])

        await poll(store, [discussed(at: 11, comment: 1)])

        XCTAssertEqual(spy.posts, [])
    }

    func testSecondCommentOnAnUnreadThreadIsAnnounced() async throws {
        let (store, spy) = try await seededStore([])
        await poll(store, [discussed(at: 10, comment: 1)])

        await poll(store, [discussed(at: 11, comment: 2)])

        XCTAssertEqual(spy.posts.map(\.body), ["Thread a", "Thread a"])
    }

    /// Read on the web and touched again later. Which comment it was no longer matters.
    func testThreadThatWasReadElsewhereIsNewAgain() async throws {
        let (store, spy) = try await seededStore([discussed(at: 10, comment: 1)])
        await poll(store, [])

        await poll(store, [discussed(at: 11, comment: 1)])

        XCTAssertEqual(spy.posts.map(\.body), ["Thread a"])
    }

    // MARK: - The threshold

    /// Emptying the inbox must not reset what has been seen.
    func testThresholdSurvivesAnEmptyInbox() async throws {
        let (store, spy) = try await seededStore([thread("a", at: 10)])

        await poll(store, [])
        await poll(store, [thread("older", at: 9)])

        XCTAssertEqual(spy.posts, [])
    }

    func testFailedOrRefusedInboxChangesNothing() async throws {
        let (store, spy) = try await seededStore([thread("a", at: 10)])

        await pollFailing(store, status: 502)
        await pollFailing(store, status: 403)
        await poll(store, [thread("a", at: 10), thread("older", at: 9)])
        XCTAssertEqual(spy.posts, [])

        await poll(store, [thread("b", at: 11), thread("a", at: 10)])
        XCTAssertEqual(spy.posts.map(\.body), ["Thread b"])
    }

    /// One busy inbox must not make the other account's threads look old.
    func testThresholdsAreSeparatePerAccount() async throws {
        let alice = try makeAccount("alice")
        let bob = try makeAccount("bob", host: "https://ghe.example.com/api/v3")
        let bobsHost = bob.apiBaseURL
        let busy = [thread("a", at: 20)]
        let quiet = [thread("b", at: 5)]
        let more = [thread("c", at: 6), thread("b", at: 5)]
        let store = AppStore(apiBaseURL: alice.apiBaseURL, accounts: [alice, bob], makeAPI: { url, _ in
            FakeGitHubAPI(notificationsResult: url == bobsHost ? quiet : busy)
        })
        let spy = SpyNotifier()
        store.notifier = spy
        await store.refresh()

        store.makeAPI = { url, _ in FakeGitHubAPI(notificationsResult: url == bobsHost ? more : busy) }
        await store.refresh()

        XCTAssertEqual(spy.posts.map(\.body), ["Thread c"])
    }

    // MARK: - Where the banner leads

    /// A failed workflow run comes without a URL. Clicking its banner did nothing.
    func testBannerWithoutASubjectURLStillLeadsSomewhere() async throws {
        let (store, spy) = try await seededStore([])

        await poll(store, [.stub(id: "ci", reason: "ci_activity", type: "CheckSuite", subjectURL: nil)])

        XCTAssertEqual(spy.posts.map(\.url?.absoluteString), ["https://github.com/octo/repo/actions"])
    }
}
