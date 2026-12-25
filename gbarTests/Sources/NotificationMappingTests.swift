import XCTest
@testable import gbar

final class NotificationMappingTests: XCTestCase {
    private func reason(_ raw: String) -> NotificationRow.Model.Reason {
        NotificationRow.Model.reason(from: raw, subjectType: "PullRequest")
    }

    func testReasonMapping() {
        XCTAssertEqual(reason("review_requested"), .reviewRequested)
        XCTAssertEqual(reason("mention"), .mention)
        XCTAssertEqual(reason("assign"), .assigned)
        XCTAssertEqual(reason("state_change"), .stateChange)
        XCTAssertEqual(reason("comment"), .commented)
        XCTAssertEqual(reason("ci_activity").label, "CI activity")
        // Unknown reasons fall back to a comment rather than failing.
        XCTAssertEqual(reason("subscribed"), .commented)
    }

    /// Watching a repo's releases gives the reason "subscribed", which says nothing about the thread.
    func testAReleaseIsNotAComment() {
        let release = GitHubNotification.stub(id: "1", reason: "subscribed", type: "Release")
        XCTAssertEqual(NotificationRow.Model(release).reason.label, "New release")
        let mention = GitHubNotification.stub(id: "2", reason: "mention", type: "Release")
        XCTAssertEqual(NotificationRow.Model(mention).reason, .mention, "a reason that says more wins")
    }

    func testSymbolMapping() {
        XCTAssertEqual(NotificationRow.Model.symbol(forSubjectType: "PullRequest"), "arrow.triangle.pull")
        XCTAssertEqual(NotificationRow.Model.symbol(forSubjectType: "Issue"), "smallcircle.circle")
        XCTAssertEqual(NotificationRow.Model.symbol(forSubjectType: "Release"), "bell")
    }

    func testModelMapsAllFields() {
        let notification = GitHubNotification.stub(
            id: "42",
            unread: false,
            reason: "mention",
            type: "Issue",
            repo: "jaylann/gbar",
            title: "Popover flickers"
        )

        let model = NotificationRow.Model(notification)

        XCTAssertEqual(model.id, "42")
        XCTAssertEqual(model.repo, "jaylann/gbar")
        XCTAssertEqual(model.title, "Popover flickers")
        XCTAssertEqual(model.reason, .mention)
        XCTAssertFalse(model.isUnread)
        XCTAssertEqual(model.symbol, "smallcircle.circle")
    }

    func testHTMLURLRewritesAPIURL() throws {
        let notification = GitHubNotification.stub(id: "1", type: "PullRequest", repo: "octo/repo")
        let api = try XCTUnwrap(URL(string: "https://api.github.com"))
        let url = try XCTUnwrap(notification.htmlURL(apiBaseURL: api))
        XCTAssertEqual(url.absoluteString, "https://github.com/octo/repo/pull/1")
    }

    func testHTMLURLUsesEnterpriseWebHost() throws {
        let notification = GitHubNotification.stub(
            id: "1",
            type: "PullRequest",
            repo: "octo/repo",
            subjectURL: "https://ghe.example.com/api/v3/repos/octo/repo/pulls/7"
        )
        let api = try XCTUnwrap(URL(string: "https://ghe.example.com/api/v3"))
        let url = try XCTUnwrap(notification.htmlURL(apiBaseURL: api))
        // Enterprise: web host is scheme+host of the API base, and the `/api/v3` prefix is
        // dropped — not string-replaced against a hardcoded `api.github.com`.
        XCTAssertEqual(url.absoluteString, "https://ghe.example.com/octo/repo/pull/7")
    }

    func testHTMLURLMapsIssueSubject() throws {
        let notification = GitHubNotification.stub(
            id: "1",
            type: "Issue",
            repo: "octo/repo",
            subjectURL: "https://api.github.com/repos/octo/repo/issues/5"
        )
        let api = try XCTUnwrap(URL(string: "https://api.github.com"))
        let url = try XCTUnwrap(notification.htmlURL(apiBaseURL: api))
        XCTAssertEqual(url.absoluteString, "https://github.com/octo/repo/issues/5")
    }

    /// Only the resource-type segment is rewritten: a repo literally named "pulls" must survive.
    /// A naive `replacingOccurrences(of: "/pulls/", …)` over the whole tail would corrupt the repo
    /// segment; the component-wise mapping touches only position 2.
    func testHTMLURLRewritesOnlyResourceSegment() throws {
        let notification = GitHubNotification.stub(
            id: "1",
            type: "PullRequest",
            repo: "octo/pulls",
            subjectURL: "https://api.github.com/repos/octo/pulls/pulls/3"
        )
        let api = try XCTUnwrap(URL(string: "https://api.github.com"))
        let url = try XCTUnwrap(notification.htmlURL(apiBaseURL: api))
        XCTAssertEqual(url.absoluteString, "https://github.com/octo/pulls/pull/3")
    }

    // MARK: - Threads without a page of their own

    private func link(
        type: String,
        subjectURL: String? = nil,
        api: String = "https://api.github.com"
    ) throws
    -> String? {
        let notification = GitHubNotification.stub(id: "1", type: type, subjectURL: subjectURL)
        return try notification.htmlURL(apiBaseURL: XCTUnwrap(URL(string: api)))?.absoluteString
    }

    /// GitHub names no URL for these, or an API URL with no page behind it: `/releases/<id>` is a
    /// 404 on the web, only `/releases/tag/<tag>` works.
    func testHTMLURLFallsBackToThePageThatListsTheSubject() throws {
        let release = "https://api.github.com/repos/octo/repo/releases/123"
        XCTAssertEqual(try link(type: "Release", subjectURL: release), "https://github.com/octo/repo/releases")
        XCTAssertEqual(try link(type: "Release"), "https://github.com/octo/repo/releases")
        XCTAssertEqual(try link(type: "CheckSuite"), "https://github.com/octo/repo/actions")
        XCTAssertEqual(try link(type: "Discussion"), "https://github.com/octo/repo/discussions")
    }

    func testHTMLURLFallsBackToTheRepoWhenSubjectURLMissing() throws {
        XCTAssertEqual(try link(type: "RepositoryVulnerabilityAlert"), "https://github.com/octo/repo")
        XCTAssertEqual(try link(type: "PullRequest"), "https://github.com/octo/repo")
        // A URL that isn't about a repo resource leads no further than the repo either.
        XCTAssertEqual(
            try link(type: "Something", subjectURL: "https://api.github.com/gists/1"),
            "https://github.com/octo/repo"
        )
    }

    func testFallbackLinksUseTheAccountsOwnHost() throws {
        XCTAssertEqual(
            try link(type: "CheckSuite", api: "https://ghe.example.com/api/v3"),
            "https://ghe.example.com/octo/repo/actions"
        )
        XCTAssertEqual(
            try link(type: "Discussion", api: "https://api.acme.ghe.com"),
            "https://acme.ghe.com/octo/repo/discussions"
        )
    }
}
