import XCTest
@testable import gbar

/// The `+42 −7` next to a PR, from both ways of loading one.
@MainActor
final class AppStoreDiffStatTests: XCTestCase {
    private let updatedAt = Date()

    private func makeStore(_ api: FakeGitHubAPI) throws -> AppStore {
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        let account = Account(login: "octocat", avatarURL: nil, kind: .oauth, apiBaseURL: url)
        return AppStore(apiBaseURL: url, accounts: [account], makeAPI: { _, _ in api })
    }

    /// Blocked, so an unchanged PR skips the detail on the next poll.
    private func api(additions: Int?, deletions: Int?) -> FakeGitHubAPI {
        var fake = FakeGitHubAPI()
        fake.defaultResult = [.stub(id: 100, number: 7, updatedAt: updatedAt)]
        fake.pullRequestResult = .stub(
            number: 7, mergeableState: "blocked", additions: additions, deletions: deletions
        )
        fake.checkRunsResult = [.stub(id: 1)]
        return fake
    }

    private func poll(_ store: AppStore, _ api: FakeGitHubAPI) async {
        store.makeAPI = { _, _ in api }
        await store.refresh()
        await store.awaitChecksHydration()
    }

    /// The first PR's numbers as "+a −d", nil when unknown.
    private func stat(_ store: AppStore) throws -> String? {
        let item = try XCTUnwrap(store.sections.first?.items.first)
        return store.diffStat(for: item).map { "+\($0.additions) −\($0.deletions)" }
    }

    func testDiffStatComesWithTheBatch() async throws {
        let fake = api(additions: 42, deletions: 7)
        let store = try makeStore(fake)

        await poll(store, fake)

        XCTAssertEqual(try stat(store), "+42 −7")
        XCTAssertEqual(fake.recorder.pullRequestCount, 0)
    }

    func testDiffStatComesWithTheRESTDetail() async throws {
        let fake = api(additions: 42, deletions: 7)
        let store = try makeStore(fake)
        store.useGraphQLBatch = false

        await poll(store, fake)

        XCTAssertEqual(try stat(store), "+42 −7")
    }

    func testMissingNumbersAreUnknownNotZero() async throws {
        let fake = api(additions: 42, deletions: nil)
        let store = try makeStore(fake)

        await poll(store, fake)

        XCTAssertNil(try stat(store))
    }

    /// An unchanged PR only has its checks read again, which say nothing about lines.
    func testUnchangedPRKeepsItsNumbers() async throws {
        let store = try makeStore(FakeGitHubAPI())
        store.useGraphQLBatch = false
        await poll(store, api(additions: 42, deletions: 7))

        let next = api(additions: 1, deletions: 1)
        await poll(store, next)

        XCTAssertEqual(next.recorder.pullRequestCount, 0, "the detail was skipped")
        XCTAssertEqual(try stat(store), "+42 −7")
    }

    func testNumbersLeaveWithTheirPR() async throws {
        let store = try makeStore(FakeGitHubAPI())
        await poll(store, api(additions: 42, deletions: 7))
        XCTAssertEqual(store.prDiffStats.count, 1)

        await poll(store, FakeGitHubAPI())

        XCTAssertTrue(store.prDiffStats.isEmpty)
    }

    func testGraphQLAsksForTheNumbers() throws {
        let ref = PRRef(repo: "octo/repo", number: 7)
        XCTAssertTrue(GitHubGraphQL.batchQuery(for: [ref]).query.contains("additions deletions"))
        let json = """
        {"data": {"r0": {"pullRequest": {
          "number": 7, "state": "OPEN", "isDraft": false, "headRefOid": "abc", "headRefName": "x",
          "additions": 42, "deletions": 7
        }}}}
        """
        let bundle = try XCTUnwrap(GitHubGraphQL.decodeBatch(Data(json.utf8), for: [ref])[ref])
        XCTAssertEqual(bundle.detail.diffStat?.additions, 42)
        XCTAssertEqual(bundle.detail.diffStat?.deletions, 7)
    }
}
