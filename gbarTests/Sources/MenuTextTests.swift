import AppKit
import XCTest
@testable import gbar

/// What the menus and prompts say and offer: the right-click menu, the question before an account is
/// removed, the kind of full-size error, and which age a row shows.
@MainActor
final class MenuTextTests: XCTestCase {
    private func account(_ login: String = "octocat", host: String = "https://api.github.com") throws -> Account {
        try Account(login: login, avatarURL: nil, kind: .oauth, apiBaseURL: XCTUnwrap(URL(string: host)))
    }

    // MARK: Right-click menu

    func testRightClickMenu() {
        let target = NSObject()
        let menu = StatusItemController.makeMenu(target: target, canRefresh: true)
        XCTAssertEqual(menu.items.map(\.title), ["Refresh", "Settings…", "", "Quit gbar"])
        XCTAssertEqual(menu.items.map(\.keyEquivalent), ["r", ",", "", "q"])
        XCTAssertTrue(menu.items[2].isSeparatorItem)
        XCTAssertTrue(menu.items[0].target === target && menu.items[1].target === target)
        XCTAssertTrue(menu.items.filter { !$0.isSeparatorItem }.allSatisfy(\.isEnabled))
    }

    func testRefreshIsOffWhenThereIsNothingToRefresh() {
        let menu = StatusItemController.makeMenu(target: NSObject(), canRefresh: false)
        menu.update() // AppKit re-validates the items as the menu opens
        XCTAssertFalse(menu.items[0].isEnabled)
        XCTAssertTrue(menu.items[1].isEnabled)
    }

    // MARK: Removing accounts

    func testRemovalNamesTheAccounts() throws {
        let alice = try account("alice")
        let bob = try account("bob")
        XCTAssertEqual(AccountRemoval.one(alice).title, "Remove alice?")
        let both = AccountRemoval.all([alice, bob]).message
        XCTAssertTrue(both.contains("alice and bob") && both.contains("their tokens"), both)
        let single = AccountRemoval.all([alice]).message
        XCTAssertTrue(single.contains("alice") && single.contains("its token"), single)
    }

    // MARK: Full-size errors

    func testErrorKindFollowsTheCause() async throws {
        let enterprise = try account(host: "https://ghe.example.com/api/v3")
        let cases: [(Error, String)] = [
            (URLError(.timedOut), "network"),
            (GitHubClient.ClientError.rateLimited(until: Date(timeIntervalSinceNow: 600)), "rateLimited"),
            (GitHubClient.ClientError.http(502), "generic"),
        ]
        for (error, expected) in cases {
            let store = AppStore(apiBaseURL: enterprise.apiBaseURL, accounts: [enterprise], makeAPI: { _, _ in
                FakeGitHubAPI(error: error)
            })
            await store.refresh()
            XCTAssertNotNil(store.lastErrorMessage)
            XCTAssertEqual("\(store.errorKind)", expected)
        }
    }

    // MARK: Status strip

    /// The quiet hint about hidden organizations is the first thing to give way.
    func testTheStripShowsTheMostPressingThing() throws {
        let alice = try account("alice")
        let store = AppStore(apiBaseURL: alice.apiBaseURL, accounts: [alice], makeAPI: { _, _ in FakeGitHubAPI() })
        XCTAssertNil(store.statusNotice)

        store.ssoLimitedAccounts = [alice.id]
        XCTAssertEqual(store.statusNotice, try .hint(XCTUnwrap(store.ssoNotice)))
        store.lastErrorMessage = "Failed to load Your PRs."
        XCTAssertEqual(store.statusNotice, .error("Failed to load Your PRs."))
        store.markSessionExpired(accountID: alice.id)
        XCTAssertEqual(store.statusNotice, .expired(AuthErrorCopy.sessionExpired))
        store.reauthStatus = .failed("The code expired.")
        XCTAssertEqual(store.statusNotice, .reconnectFailed("The code expired."))
        // An answer to what the user just did. It has no button, so it can't have a wrong one.
        store.actionError = "octo/repo #7: GitHub refused."
        XCTAssertEqual(store.statusNotice, .actionFailed("octo/repo #7: GitHub refused."))
        store.reauthStatus = .awaitingAuthorization(code: "ABCD-1234")
        XCTAssertEqual(store.statusNotice, .enterCode("ABCD-1234"))
    }

    // MARK: Ages

    /// The lists are sorted by the last update, so any other date would look random.
    func testPRAndIssueRowsShowTheUpdatedAge() throws {
        let updated = Date(timeIntervalSinceNow: -7200)
        let issue = SearchIssue.stub(id: 1, number: 1, updatedAt: updated)
        XCTAssertNotEqual(issue.createdAt, issue.updatedAt)
        for meta in [PRRow(issue: issue).meta, IssueRow(issue: issue).meta] {
            guard case let .updated(date) = try XCTUnwrap(meta.items.last) else {
                return XCTFail("the last item is \(String(describing: meta.items.last))")
            }
            XCTAssertEqual(date, issue.updatedAt)
        }
    }
}
