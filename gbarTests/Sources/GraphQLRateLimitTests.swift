import XCTest
@testable import gbar

/// GraphQL reports a spent budget as HTTP 200 with an `errors` entry. Read as a generic failure it
/// sent every PR through the REST fallback, on every poll.
final class GraphQLRateLimitTests: XCTestCase {
    private let refs = [PRRef(repo: "octo/repo", number: 7)]

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    /// The error a batch throws for one canned response.
    private func batchError(
        status: Int = 200,
        headers: [String: String] = [:],
        json: String
    ) async throws
    -> Error? {
        MockURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)
            )
            return (response, Data(json.utf8))
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let client = try GitHubClient(
            baseURL: XCTUnwrap(URL(string: "https://api.github.com")),
            token: "test-token",
            session: URLSession(configuration: config)
        )
        do {
            _ = try await client.pullRequestBatch(refs)
            return nil
        } catch {
            return error
        }
    }

    /// The budget is GraphQL's own, so it isn't a limit like the ones REST reports.
    func testSpentBudgetCarriesItsResetTime() async throws {
        let reset = Date(timeIntervalSince1970: 1_900_000_000)
        let error = try await batchError(
            headers: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1900000000"],
            json: #"{"errors":[{"type":"RATE_LIMITED","message":"API rate limit exceeded for user ID 1."}]}"#
        )
        XCTAssertEqual(error as? GitHubGraphQL.BudgetSpent, .init(until: reset))
    }

    /// GitHub has used both spellings.
    func testShortSpellingIsTheBudgetToo() async throws {
        let error = try await batchError(
            json: #"{"data":null,"errors":[{"type":"RATE_LIMIT","message":"API rate limit already exceeded."}]}"#
        )
        XCTAssertEqual(error as? GitHubGraphQL.BudgetSpent, .init(until: nil))
    }

    /// The secondary limit is known by its message, whatever type comes with it.
    func testSecondaryLimitIsRecognisedByItsMessage() async throws {
        for type in ["", #""type":"RATE_LIMITED","#] {
            let error = try await batchError(
                headers: ["Retry-After": "60"],
                json: #"{"errors":[{\#(type)"message":"You have exceeded a secondary rate limit. Please wait."}]}"#
            )
            guard case let .rateLimited(until?) = error as? GitHubClient.ClientError else {
                return XCTFail("expected a limit, got \(error as Any)")
            }
            XCTAssertEqual(until.timeIntervalSinceNow, 60, accuracy: 3)
        }
    }

    func testForbiddenFormIsALimitToo() async throws {
        let error = try await batchError(
            status: 403,
            json: #"{"message":"You have exceeded a secondary rate limit."}"#
        )
        XCTAssertEqual(error as? GitHubClient.ClientError, .rateLimited(until: nil))
    }

    /// Anything else still falls back to REST, which older Enterprise servers depend on.
    func testOtherErrorsStayGeneric() async throws {
        let error = try await batchError(
            json: #"{"errors":[{"type":"FIELD_ERROR","message":"Field 'x' doesn't exist"}]}"#
        )
        XCTAssertEqual(error as? GitHubClient.ClientError, .graphQL("Field 'x' doesn't exist"))
    }
}
