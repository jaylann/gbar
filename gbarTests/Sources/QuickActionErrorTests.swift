import XCTest
@testable import gbar

/// What the menu says when GitHub refuses an approval or a merge: which PR, and why.
@MainActor
final class QuickActionErrorTests: XCTestCase {
    private enum Action: String, CaseIterable {
        case approve
        case merge
    }

    /// The banner text after `action` failed with `error`, on a PR of an account at `host`.
    private func message(
        _ action: Action, failingWith error: Error, host: String = "https://api.github.com"
    ) async throws
    -> String {
        let url = try XCTUnwrap(URL(string: host))
        let account = Account(login: "octocat", avatarURL: nil, kind: .oauth, apiBaseURL: url)
        var fake = FakeGitHubAPI()
        fake.actionError = error
        let store = AppStore(apiBaseURL: url, accounts: [account], makeAPI: { [fake] _, _ in fake })
        let item = AccountItem(account: account, issue: .stub(id: 1, number: 7))
        switch action {
        case .approve: await store.approve(item)
        case .merge: await store.merge(item, method: .merge)
        }
        return try XCTUnwrap(store.actionError)
    }

    func testEveryRefusalNamesThePRAndTheReason() async throws {
        let reasons: [(code: Int, word: String)] = [
            (403, "write access"), (404, "find this PR"), (422, "closed"), (503, "trouble"), (418, "418"),
        ]
        for action in Action.allCases {
            for (code, word) in reasons {
                let text = try await message(action, failingWith: GitHubClient.ClientError.http(code))
                XCTAssertTrue(text.hasPrefix("octo/repo #7"), "\(action) \(code): \(text)")
                XCTAssertTrue(text.contains(word), "\(action) \(code): \(text)")
            }
        }
    }

    /// Polls come every minute, and a refusal takes longer than that to read and act on.
    func testTheReasonOutlivesARefresh() async throws {
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        let account = Account(login: "octocat", avatarURL: nil, kind: .oauth, apiBaseURL: url)
        var fake = FakeGitHubAPI(defaultResult: [.stub(id: 1, number: 7)], notificationsResult: [.stub(id: "1")])
        fake.actionError = GitHubClient.ClientError.http(405)
        let store = AppStore(apiBaseURL: url, accounts: [account], makeAPI: { [fake] _, _ in fake })
        await store.refresh()
        let item = try XCTUnwrap(store.sections.first?.items.first)
        let actions: [(String, () async -> Void)] = [
            ("octo/repo #7", { await store.approve(item) }),
            ("octo/repo #7", { await store.merge(item, method: .merge) }),
            ("as read", { await store.markAllRead() }),
        ]
        for (word, action) in actions {
            await action()
            await store.refresh()
            let notice = String(describing: store.statusNotice)
            XCTAssertTrue(notice.contains(word), "after a refresh the strip says \(notice)")
        }
    }

    /// The next action answers for itself, and a sign-out leaves nothing to answer for.
    func testTheReasonGoesWithTheNextActionAndASignOut() async throws {
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        let account = Account(login: "octocat", avatarURL: nil, kind: .oauth, apiBaseURL: url)
        let store = AppStore(apiBaseURL: url, accounts: [account], makeAPI: { _, _ in FakeGitHubAPI() })
        store.lastErrorMessage = "Failed to load Mine."
        let item = AccountItem(account: account, issue: .stub(id: 1, number: 7))
        let actions: [() async -> Void] = [
            { await store.approve(item) },
            { await store.merge(item, method: .merge) },
            { await store.markRead(AccountNotification(account: account, notification: .stub(id: "1"))) },
        ]
        for action in actions {
            store.actionError = "old"
            await action()
            XCTAssertNil(store.actionError)
            XCTAssertEqual(store.lastErrorMessage, "Failed to load Mine.", "a merge doesn't repair a failed load")
        }
        store.actionError = "old"
        store.signOutAll()
        XCTAssertNil(store.actionError)
    }

    func testABlockedMergeSaysWhatBlocksIt() async throws {
        let text = try await message(.merge, failingWith: GitHubClient.ClientError.http(405))
        XCTAssertTrue(text.hasPrefix("octo/repo #7"), text)
        XCTAssertTrue(text.contains("checks") && text.contains("reviews"), text)
    }

    /// The sign-in wording sends people to a settings field that has nothing to do with this.
    func testNoRefusalPointsAtTheSignInForm() async throws {
        for action in Action.allCases {
            for code in [403, 404, 405, 409, 422, 500] {
                let text = try await message(action, failingWith: GitHubClient.ClientError.http(code))
                XCTAssertFalse(text.contains("Advanced"), "\(action) \(code): \(text)")
                XCTAssertFalse(text.lowercased().contains("sign-in"), "\(action) \(code): \(text)")
            }
        }
    }

    func testANetworkErrorNamesTheHost() async throws {
        for action in Action.allCases {
            let text = try await message(
                action, failingWith: URLError(.notConnectedToInternet), host: "https://ghe.example.com/api/v3"
            )
            XCTAssertTrue(text.hasPrefix("octo/repo #7"), text)
            XCTAssertTrue(text.contains("ghe.example.com"), text)
            XCTAssertTrue(text.contains("connection"), text)
        }
    }

    /// Nothing retries an action on its own, so the text must not promise it.
    func testARateLimitSaysWhenToTryAgain() async throws {
        let error = GitHubClient.ClientError.rateLimited(until: Date(timeIntervalSinceNow: 600))
        for action in Action.allCases {
            let text = try await message(action, failingWith: error)
            XCTAssertTrue(text.hasPrefix("octo/repo #7"), text)
            XCTAssertTrue(text.lowercased().contains("limit"), text)
            XCTAssertFalse(text.contains("retrying"), text)
        }
    }
}
