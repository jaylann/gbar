import XCTest
@testable import gbar

/// Unit tests for the pure, account-aware `NotificationDiff` set math. State (baselines,
/// seeding, toggles) lives in `AppStore` and is covered by `AppStoreNotificationTests`.
final class NotificationDiffTests: XCTestCase {
    private func account(_ login: String = "octocat", host: String = "https://api.github.com") throws -> Account {
        try Account(login: login, avatarURL: nil, kind: .oauth, apiBaseURL: XCTUnwrap(URL(string: host)))
    }

    // MARK: - Inbox

    func testNewNotificationsReturnsOnlyUnseenUnreadThreads() throws {
        let threshold = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-01T12:00:00Z"))
        let last = NotificationDiff.InboxBaseline(threshold: threshold, unread: ["5": "comment-1", "6": nil])
        let later = "2026-01-01T12:00:01Z"
        let threads: [GitHubNotification] = [
            .stub(id: "1", updatedAt: "2026-01-01T12:00:00Z"), // what the threshold came from
            .stub(id: "2", updatedAt: later),
            .stub(id: "3", unread: false, updatedAt: "2026-01-01T13:00:00Z"), // read — never notified
            .stub(id: "4", updatedAt: "2025-06-01T00:00:00Z"), // merely paged in
            .stub(id: "5", latestCommentURL: "comment-1", updatedAt: later), // only edited
            .stub(id: "6", latestCommentURL: "comment-1", updatedAt: later), // its first comment
        ]

        let new = NotificationDiff.newNotifications(since: last, in: threads)

        XCTAssertEqual(new.map(\.id), ["2", "6"])
    }

    func testNextInboxBaselineHoldsOnlyWhatIsUnreadNow() throws {
        let noon = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-01T12:00:00Z"))
        let last = NotificationDiff.InboxBaseline(threshold: noon, unread: ["1": "comment-1"])

        let next = NotificationDiff.nextBaseline(previous: last, threads: [
            .stub(id: "2", latestCommentURL: "comment-2", updatedAt: "2026-01-01T11:00:00Z"),
            .stub(id: "3", unread: false, updatedAt: "2026-01-01T10:00:00Z"),
            .stub(id: "4", updatedAt: "2026-01-01T09:00:00Z"),
        ])

        XCTAssertEqual(next.threshold, noon, "never moves back")
        XCTAssertEqual(next.unread, ["2": "comment-2", "4": nil])
    }

    // MARK: - Sections

    func testSectionItemKeyScopesByAccount() throws {
        let alice = try account("alice")
        let bob = try account("bob")

        XCTAssertNotEqual(
            NotificationDiff.sectionItemKey(account: alice, issue: .stub(id: 1)),
            NotificationDiff.sectionItemKey(account: bob, issue: .stub(id: 1))
        )
    }

    // MARK: - Recency gate

    func testIsRecentlyActiveTrueForItemUpdatedWithinWindow() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let issue = SearchIssue.stub(id: 1, updatedAt: now.addingTimeInterval(-3600)) // 1h ago
        XCTAssertTrue(NotificationDiff.isRecentlyActive(issue, now: now, window: 24 * 60 * 60))
    }

    func testIsRecentlyActiveFalseForStaleItem() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let issue = SearchIssue.stub(id: 1, updatedAt: now.addingTimeInterval(-48 * 3600)) // 2 days ago
        XCTAssertFalse(NotificationDiff.isRecentlyActive(issue, now: now, window: 24 * 60 * 60))
    }

    func testIsRecentlyActiveTreatsBoundaryAsInclusive() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let issue = SearchIssue.stub(id: 1, updatedAt: now.addingTimeInterval(-24 * 60 * 60)) // exactly at edge
        XCTAssertTrue(NotificationDiff.isRecentlyActive(issue, now: now, window: 24 * 60 * 60))
    }

    func testIsRecentlyActiveFallsBackToCreatedAtWhenUpdatedAtMissing() throws {
        // Payload without `updated_at`: the gate must fall back to `created_at`.
        let json = """
        {
          "id": 1, "number": 1, "title": "x",
          "html_url": "https://github.com/octo/repo/pull/1",
          "state": "open", "created_at": "2026-01-01T00:00:00Z",
          "user": { "login": "jaylann", "avatar_url": null },
          "repository_url": "https://api.github.com/repos/octo/repo",
          "pull_request": { "html_url": "https://github.com/octo/repo/pull/1", "merged_at": null },
          "draft": false
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let issue = try decoder.decode(SearchIssue.self, from: Data(json.utf8))
        let created = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-01T00:00:00Z"))

        XCTAssertNil(issue.updatedAt)
        XCTAssertTrue(NotificationDiff.isRecentlyActive(issue, now: created.addingTimeInterval(60), window: 3600))
        XCTAssertFalse(NotificationDiff.isRecentlyActive(issue, now: created.addingTimeInterval(7200), window: 3600))
    }

    // MARK: - CI status

    private func ci(_ status: CIStatus, on sha: String = "aaa") -> NotificationDiff.CheckBaseline {
        NotificationDiff.CheckBaseline(status: status, headSHA: sha)
    }

    func testCheckStatusChangedNotifiesOnPendingToSuccess() {
        XCTAssertTrue(NotificationDiff.checkStatusChanged(previous: ci(.pending), new: ci(.success)))
    }

    func testCheckStatusChangedNotifiesOnSuccessToFailure() {
        XCTAssertTrue(NotificationDiff.checkStatusChanged(previous: ci(.success), new: ci(.failure)))
    }

    func testCheckStatusChangedIgnoresUnchangedTerminalStatus() {
        XCTAssertFalse(NotificationDiff.checkStatusChanged(previous: ci(.success), new: ci(.success)))
    }

    func testCheckStatusChangedNotifiesOnTheSameResultForANewCommit() {
        XCTAssertTrue(NotificationDiff.checkStatusChanged(previous: ci(.failure), new: ci(.failure, on: "bbb")))
    }

    func testCheckStatusChangedIgnoresFirstObservation() {
        // No prior status → first time we've seen this PR's CI; stay quiet.
        XCTAssertFalse(NotificationDiff.checkStatusChanged(previous: nil, new: ci(.failure)))
    }

    func testCheckStatusChangedIgnoresNonTerminalNewStatus() {
        XCTAssertFalse(NotificationDiff.checkStatusChanged(previous: ci(.success), new: ci(.pending)))
        XCTAssertFalse(NotificationDiff.checkStatusChanged(previous: ci(.success), new: ci(.pending, on: "bbb")))
    }

    func testNeutralOnlyReplacesABaselineForANewCommit() {
        let passed = ci(.success)
        XCTAssertEqual(NotificationDiff.nextBaseline(previous: passed, new: ci(.neutral)), passed)
        XCTAssertEqual(NotificationDiff.nextBaseline(previous: passed, new: ci(.pending)), ci(.pending))
        let next = ci(.neutral, on: "bbb")
        XCTAssertEqual(NotificationDiff.nextBaseline(previous: passed, new: next), next)
        XCTAssertEqual(NotificationDiff.nextBaseline(previous: nil, new: next), next)
    }
}
