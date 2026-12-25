import XCTest
@testable import gbar

/// Inbox paging and the line between "rate limited" and "refused", over the real HTTP boundary.
final class GitHubClientInboxTests: XCTestCase {
    private func makeClient() throws -> GitHubClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let baseURL = try XCTUnwrap(URL(string: "https://api.github.com"))
        return GitHubClient(baseURL: baseURL, token: "test-token", session: URLSession(configuration: config))
    }

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    // MARK: - Paging

    /// Serve `pages` inbox pages; each thread's id is `<page>-<index>` unless `ids` overrides it.
    private func stubInbox(pages: Int, log: QueryLog, ids: @escaping @Sendable (Int) -> [String]) {
        MockURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            log.record(query)
            let page = Int(query.first { $0.name == "page" }?.value ?? "1") ?? 1
            let headers = page < pages ? ["Link": "<\(url)>; rel=\"next\""] : [:]
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
            )
            let threads = ids(page).map { id in
                """
                {"id":"\(id)","unread":true,"reason":"mention","updated_at":"2026-01-01T00:00:00Z",
                 "subject":{"title":"T","type":"Issue","url":null},"repository":{"full_name":"octo/repo"}}
                """
            }
            return (response, Data("[\(threads.joined(separator: ","))]".utf8))
        }
    }

    func testInboxFollowsPages() async throws {
        let log = QueryLog()
        stubInbox(pages: 3, log: log) { ["\($0)-a", "\($0)-b"] }

        let threads = try await makeClient().notifications()

        XCTAssertEqual(threads.map(\.id), ["1-a", "1-b", "2-a", "2-b", "3-a", "3-b"])
        XCTAssertEqual(log.values("page"), ["1", "2", "3"])
        XCTAssertEqual(log.values("per_page"), ["50", "50", "50"])
    }

    func testInboxStopsAtThePageCap() async throws {
        let log = QueryLog()
        stubInbox(pages: 100, log: log) { ["\($0)"] }

        let threads = try await makeClient().notifications()

        XCTAssertEqual(threads.count, 4)
        XCTAssertEqual(log.values("page"), ["1", "2", "3", "4"])
    }

    /// A thread that arrives between two page requests pushes the last one onto the next page.
    /// Listing it twice would give two rows the same identity.
    func testInboxDropsThreadsRepeatedAcrossPages() async throws {
        stubInbox(pages: 2, log: QueryLog()) { $0 == 1 ? ["a", "b"] : ["b", "c"] }

        let threads = try await makeClient().notifications()

        XCTAssertEqual(threads.map(\.id), ["a", "b", "c"])
    }

    // MARK: - Rate limit or refusal

    private func searchError(status: Int, headers: [String: String]) async throws -> GitHubClient.ClientError? {
        MockURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)
            )
            return (response, Data())
        }
        do {
            _ = try await makeClient().searchIssues("is:open")
            return nil
        } catch let error as GitHubClient.ClientError {
            return error
        }
    }

    func testAny429IsALimit() async throws {
        let error = try await searchError(status: 429, headers: [:])
        XCTAssertEqual(error, .rateLimited(until: nil))
    }

    /// With budget left, the reset time belongs to the hourly budget, not to this limit. Waiting
    /// for it would stop polling for up to an hour.
    func testResetTimeIsIgnoredWhileBudgetRemains() async throws {
        let reset = String(Int(Date().addingTimeInterval(3000).timeIntervalSince1970))
        let error = try await searchError(
            status: 429,
            headers: ["X-RateLimit-Remaining": "42", "X-RateLimit-Reset": reset]
        )
        XCTAssertEqual(error, .rateLimited(until: nil))
    }

    func testRetryAfterIsUsedWhileBudgetRemains() async throws {
        let reset = String(Int(Date().addingTimeInterval(3000).timeIntervalSince1970))
        let error = try await searchError(
            status: 403,
            headers: ["Retry-After": "30", "X-RateLimit-Remaining": "42", "X-RateLimit-Reset": reset]
        )
        guard case let .rateLimited(until?) = error else { return XCTFail("expected a limit, got \(error as Any)") }
        XCTAssertEqual(until.timeIntervalSinceNow, 30, accuracy: 3)
    }
}

/// The query items of every request a paginated call made, in order. Shared by the topic files that
/// test paging.
final class QueryLog: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [[URLQueryItem]] = []

    func record(_ query: [URLQueryItem]) {
        lock.withLock { requests.append(query) }
    }

    func values(_ name: String) -> [String?] {
        lock.withLock { requests.map { query in query.first { $0.name == name }?.value } }
    }
}
