import XCTest
@testable import gbar

/// GraphQL has an hourly budget of its own. Once it is spent, CI has to wait for it, and nothing
/// else does.
@MainActor
final class AppStoreGraphQLBudgetTests: XCTestCase {
    private let spent = #"{"errors":[{"type":"RATE_LIMITED","message":"API rate limit exceeded for user ID 1."}]}"#
    private let secondary = #"{"errors":[{"message":"You have exceeded a secondary rate limit."}]}"#
    private let passing = """
    {"data": {"r0": {"viewerPermission": "WRITE", "pullRequest": {
      "number": 7, "state": "OPEN", "isDraft": false, "headRefOid": "abc", "headRefName": "x",
      "commits": {"nodes": [{"commit": {"statusCheckRollup": {"contexts": {"nodes": [
        {"__typename": "CheckRun", "databaseId": 1, "name": "ci", "status": "COMPLETED", "conclusion": "SUCCESS"}
      ]}}}}]}
    }}}}
    """

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    /// Accounts over the live client, each with its login as the token.
    private func makeStore(_ logins: String...) throws -> AppStore {
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        let accounts = logins.map { Account(login: $0, avatarURL: nil, kind: .oauth, apiBaseURL: url) }
        let store = AppStore(apiBaseURL: url, accounts: accounts, makeAPI: { baseURL, token in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockURLProtocol.self]
            return GitHubClient(baseURL: baseURL, token: token, session: URLSession(configuration: config))
        })
        store.tokenForAccount = { $0.login }
        store.savedQueries = [SearchQuery.Section(id: "q", title: "Mine", query: "is:open is:pr", kind: .prs)]
        return store
    }

    /// Poll once. Every account has PR #7; `graphQL` answers per login. Returns the requests made, as
    /// "login path".
    private func poll(
        _ store: AppStore,
        graphQL: [String: String],
        resetsIn delay: TimeInterval = 600
    ) async
    -> [String] {
        let log = RequestLog()
        let reset = String(Int(Date().timeIntervalSince1970 + delay))
        let search = """
        {"total_count": 1, "incomplete_results": false, "items": [
          {"id": 7, "number": 7, "title": "PR", "state": "open", "html_url": "https://github.com/octo/repo/pull/7",
           "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z",
           "repository_url": "https://api.github.com/repos/octo/repo",
           "pull_request": {"html_url": null, "merged_at": null}}
        ]}
        """
        MockURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let login = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(
                of: "Bearer ",
                with: ""
            ) ?? ""
            log.append("\(login) \(url.path)")
            var json = "[]"
            var headers: [String: String] = [:]
            if url.path == "/search/issues" {
                json = search
            } else if url.path == "/graphql" {
                json = graphQL[login] ?? "{}"
                headers = ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": reset]
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
            return try (XCTUnwrap(response), Data(json.utf8))
        }
        await store.refresh()
        await store.awaitChecksHydration()
        return log.entries
    }

    private func status(_ store: AppStore, _ login: String) -> CIStatus? {
        store.prChecks[PRCheckKey(accountID: login, prID: 7)]?.status
    }

    func testSpentBudgetPausesNothingButCI() async throws {
        let store = try makeStore("octocat")
        _ = await poll(store, graphQL: ["octocat": passing])
        XCTAssertEqual(status(store, "octocat"), .success)

        let requests = await poll(store, graphQL: ["octocat": spent])

        XCTAssertFalse(store.isRateLimited)
        XCTAssertNil(store.lastErrorMessage)
        XCTAssertEqual(status(store, "octocat"), .success, "what was known stays")
        XCTAssertFalse(requests.contains { $0.contains("/repos/") }, "no fallback to REST: \(requests)")
    }

    func testCIWaitsForTheBudgetToReset() async throws {
        let store = try makeStore("octocat")
        _ = await poll(store, graphQL: ["octocat": spent])

        let waiting = await poll(store, graphQL: ["octocat": passing])

        XCTAssertTrue(waiting.contains("octocat /search/issues"), "everything else goes on")
        XCTAssertTrue(waiting.contains("octocat /notifications"))
        XCTAssertFalse(waiting.contains("octocat /graphql"))
        XCTAssertNil(status(store, "octocat"))
    }

    func testCILoadsAgainAfterTheReset() async throws {
        let store = try makeStore("octocat")
        _ = await poll(store, graphQL: ["octocat": spent], resetsIn: -1)

        _ = await poll(store, graphQL: ["octocat": passing])

        XCTAssertEqual(status(store, "octocat"), .success)
    }

    func testBudgetIsPerAccount() async throws {
        let store = try makeStore("alice", "bob")
        _ = await poll(store, graphQL: ["alice": spent, "bob": passing])
        XCTAssertEqual(status(store, "bob"), .success)

        let requests = await poll(store, graphQL: ["alice": passing, "bob": passing])

        XCTAssertTrue(requests.contains("bob /graphql"))
        XCTAssertFalse(requests.contains("alice /graphql"))
    }

    /// The secondary limit guards against too many requests of any kind.
    func testSecondaryLimitStillStopsEverything() async throws {
        let store = try makeStore("octocat")

        _ = await poll(store, graphQL: ["octocat": secondary])

        XCTAssertTrue(store.isRateLimited)
        XCTAssertNotNil(store.lastErrorMessage)
    }
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []

    var entries: [String] {
        lock.withLock { log }
    }

    func append(_ entry: String) {
        lock.withLock { log.append(entry) }
    }
}
