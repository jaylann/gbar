import XCTest
@testable import gbar

/// Commits with more check runs than fit in one answer. A list that was cut short must never look
/// like a pass: the failure may be in the part nobody read.
final class GitHubClientChecksTests: XCTestCase {
    private let ref = PRRef(repo: "octo/repo", number: 7)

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

    /// Answers the GraphQL batch with `batch` and `pages` pages of check runs, two per page, all
    /// passed but the very last one. `restStatus` makes the REST half fail.
    private func stub(batch: String = "{}", pages: Int, restStatus: Int = 200, log: QueryLog = QueryLog()) {
        MockURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            func answer(_ json: String, status: Int = 200, headers: [String: String] = [:]) throws
            -> (HTTPURLResponse, Data) {
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)
                return try (XCTUnwrap(response), Data(json.utf8))
            }
            if url.path == "/graphql" { return try answer(batch) }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            log.record(query)
            guard restStatus == 200 else { return try answer("{}", status: restStatus) }
            let page = Int(query.first { $0.name == "page" }?.value ?? "1") ?? 1
            let headers = page < pages ? ["Link": "<\(url)>; rel=\"next\""] : [:]
            if url.path.hasSuffix("/reviews") {
                let review = #"{"user": {"login": "octocat", "avatar_url": null}, "state": "APPROVED"}"#
                return try answer("[\(review)]", headers: headers)
            }
            let runs = (0..<2).map { index in
                let failed = page == pages && index == 1
                return """
                {"id": \(page * 10 + index), "name": "check", "status": "completed",
                 "conclusion": "\(failed ? "failure" : "success")"}
                """
            }
            return try answer(#"{"check_runs": [\#(runs.joined(separator: ","))]}"#, headers: headers)
        }
    }

    /// One PR node whose first page of contexts holds a single passed run.
    private func batch(moreContexts: Bool = false, moreReviews: Bool = false, extraNode: String = "") -> String {
        """
        {"data": {"r0": {"viewerPermission": "WRITE", "pullRequest": {
          "number": 7, "state": "OPEN", "isDraft": false,
          "headRefOid": "abc123", "headRefName": "feature/x", "databaseId": 700,
          "author": {"login": "contributor"},
          "reviews": {"pageInfo": {"hasPreviousPage": \(moreReviews)}, "nodes": []},
          "commits": {"nodes": [{"commit": {"statusCheckRollup": {"contexts": {
            "pageInfo": {"hasNextPage": \(moreContexts)},
            "nodes": [{"__typename": "CheckRun", "databaseId": 1, "name": "check",
                       "status": "COMPLETED", "conclusion": "SUCCESS"}\(extraNode)]
          }}}}]}
        }}}}
        """
    }

    // MARK: - REST

    func testCheckRunsAreReadToTheLastPage() async throws {
        let log = QueryLog()
        stub(pages: 3, log: log)

        let list = try await makeClient().checkRuns(repo: "octo/repo", ref: "abc123")

        XCTAssertEqual(list.runs.count, 6)
        XCTAssertFalse(list.isTruncated)
        XCTAssertEqual(list.ciRollup, .failure, "the failure is on the last page")
        XCTAssertEqual(log.values("per_page"), ["100", "100", "100"])
        XCTAssertEqual(log.values("page"), ["1", "2", "3"])
    }

    /// Nothing but passes up to the cap, and a failure nobody got to see behind it.
    func testListCutAtThePageCapIsNoPass() async throws {
        let log = QueryLog()
        stub(pages: GitHubClient.checkRunsPageCap + 1, log: log)

        let list = try await makeClient().checkRuns(repo: "octo/repo", ref: "abc123")

        XCTAssertEqual(log.values("page").count, GitHubClient.checkRunsPageCap)
        XCTAssertTrue(list.isTruncated)
        XCTAssertEqual(list.ciRollup, .neutral)
    }

    func testCutListStillReportsWhatItKnows() {
        let failed = CheckRunList(runs: [.stub(id: 1), .stub(id: 2, conclusion: "failure")], isTruncated: true)
        let running = CheckRunList(
            runs: [.stub(id: 1), .stub(id: 2, status: "in_progress", conclusion: nil)],
            isTruncated: true
        )
        XCTAssertEqual(failed.ciRollup, .failure)
        XCTAssertEqual(running.ciRollup, .pending)
        XCTAssertNil(CheckRunList(runs: [], isTruncated: true).ciRollup)
    }

    // MARK: - GraphQL

    func testCompleteBatchAsksNothingElse() async throws {
        let log = QueryLog()
        stub(batch: batch(), pages: 1, log: log)

        let bundle = try await makeClient().pullRequestBatch([ref])[ref]

        XCTAssertEqual(bundle?.checkRuns.map(\.id), [1])
        XCTAssertEqual(log.values("page"), [])
    }

    func testTruncatedChecksAreReadOverREST() async throws {
        stub(batch: batch(moreContexts: true), pages: 2)

        let bundle = try await makeClient().pullRequestBatch([ref])[ref]

        XCTAssertEqual(bundle?.checkRuns.map(\.id), [10, 11, 20, 21])
        XCTAssertEqual(bundle?.checkRuns.ciRollup, .failure)
    }

    /// The viewer's own verdict can be older than the last 100 reviews.
    func testTruncatedReviewsAreReadOverREST() async throws {
        stub(batch: batch(moreReviews: true), pages: 1)

        let bundle = try await makeClient().pullRequestBatch([ref])[ref]

        XCTAssertEqual(bundle?.reviews.map(\.state), ["APPROVED"])
        XCTAssertEqual(bundle?.checkRuns.map(\.id), [1], "the checks were complete")
    }

    /// GitHub nulls a check this token may not read. It used to fail the whole batch, which sent
    /// every PR through three REST requests on every poll.
    func testUnreadableCheckDoesNotFailTheBatch() async throws {
        stub(batch: batch(extraNode: ", null"), pages: 1)

        let bundle = try await makeClient().pullRequestBatch([ref])[ref]

        XCTAssertEqual(bundle?.checkRuns.map(\.id), [10, 11], "REST knows the whole list")
    }

    /// REST is down as well, so the part we have must not pass for the whole.
    func testFailedCompletionLeavesNoPass() async throws {
        stub(batch: batch(moreContexts: true), pages: 1, restStatus: 502)

        let bundles = try await makeClient().pullRequestBatch([ref])
        let bundle = try XCTUnwrap(bundles[ref])
        let state = AppStore.state(from: bundle, login: "octocat", repo: "octo/repo")

        XCTAssertTrue(bundle.checksTruncated)
        XCTAssertEqual(state.checks?.status, .neutral)
    }

    func testRateLimitWhileCompletingIsReported() async throws {
        stub(batch: batch(moreContexts: true), pages: 1, restStatus: 429)

        do {
            _ = try await makeClient().pullRequestBatch([ref])
            XCTFail("a limit means to stop asking")
        } catch let error as GitHubClient.ClientError {
            XCTAssertEqual(error, .rateLimited(until: nil))
        }
    }
}
