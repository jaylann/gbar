import XCTest
@testable import gbar

/// What happens to a row between a quick action and the row leaving the list: `HeldRows` keeps it
/// listed, `QuickActionOutcome` decides whether it may show the success checkmark.
@MainActor
final class RowActionTests: XCTestCase {
    private struct Boom: Error {}

    private func account(_ login: String = "octocat") throws -> Account {
        try Account(
            login: login, avatarURL: nil, kind: .oauth,
            apiBaseURL: XCTUnwrap(URL(string: "https://api.github.com"))
        )
    }

    private func section(
        _ id: String = "prs",
        items: [Int],
        account login: String = "octocat"
    ) throws
    -> LoadedSection {
        let account = try account(login)
        return LoadedSection(
            id: id,
            title: id,
            query: "is:pr",
            items: items.map { AccountItem(account: account, issue: .stub(id: $0, number: $0)) },
            kind: .prs
        )
    }

    private func ids(_ sections: [LoadedSection]) -> [[Int]] {
        sections.map { $0.items.map(\.issue.id) }
    }

    // MARK: HeldRows

    func testHeldRowStaysAtItsPlaceAfterTheStoreDropsIt() throws {
        var held = HeldRows()
        try held.hold(["octocat#2"], sections: [section(items: [1, 2, 3])], notifications: [])

        let dropped = try [section(items: [1, 3])]
        XCTAssertEqual(ids(held.restoring(dropped) { _ in true }), [[1, 2, 3]])

        held.release(["octocat#2"])
        XCTAssertEqual(ids(held.restoring(dropped) { _ in true }), [[1, 3]])
    }

    /// A failed action leaves the row in the store: holding it must not list it twice, and
    /// releasing it must not remove it.
    func testHeldRowTheStoreStillHasIsListedOnce() throws {
        var held = HeldRows()
        let sections = try [section(items: [1, 2, 3])]
        held.hold(["octocat#2"], sections: sections, notifications: [])
        XCTAssertEqual(ids(held.restoring(sections) { _ in true }), [[1, 2, 3]])

        held.release(["octocat#2"])
        XCTAssertEqual(ids(held.restoring(sections) { _ in true }), [[1, 2, 3]])
    }

    /// The same PR can sit in several sections, and it can be the last row of one.
    func testHeldRowIsKeptInEverySectionItWasIn() throws {
        var held = HeldRows()
        try held.hold(
            ["octocat#2"], sections: [section("a", items: [2]), section("b", items: [1, 2])], notifications: []
        )
        let dropped = try [section("a", items: []), section("b", items: [1])]
        XCTAssertEqual(ids(held.restoring(dropped) { _ in true }), [[2], [1, 2]])
    }

    func testSeveralHeldRowsKeepTheirOrder() throws {
        let account = try account()
        let inbox = (1...4).map { AccountNotification(account: account, notification: .stub(id: "\($0)")) }
        var held = HeldRows()
        // "Mark all as read" holds everything and the store then drops everything.
        held.hold(Set(inbox.map(\.id)), sections: [], notifications: inbox)
        let dropped: [AccountNotification] = []
        XCTAssertEqual(held.restoring(dropped) { _ in true }.map(\.id), inbox.map(\.id))

        // A row that arrived meanwhile stays, and the held ones keep their order around it.
        let new = AccountNotification(account: account, notification: .stub(id: "9"))
        XCTAssertEqual(
            held.restoring([new]) { _ in true }.map(\.notification.id), ["1", "2", "3", "4", "9"]
        )
    }

    func testHeldRowIsHiddenOutsideItsAccountScope() throws {
        var held = HeldRows()
        try held.hold(["octocat#2"], sections: [section(items: [2])], notifications: [])
        let other = try [section(items: [7], account: "monalisa")]
        XCTAssertEqual(ids(held.restoring(other) { $0.id == "monalisa" }), [[7]])
    }

    func testReleaseEndsTheFade() {
        var held = HeldRows()
        held.fade(["octocat#2"])
        XCTAssertEqual(held.fading, ["octocat#2"])
        held.release(["octocat#2"])
        XCTAssertTrue(held.fading.isEmpty)
    }

    // MARK: QuickActionOutcome

    private func loadedStore(_ fake: FakeGitHubAPI) async throws -> (store: AppStore, item: AccountItem) {
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        let store = try AppStore(apiBaseURL: url, accounts: [account()], makeAPI: { _, _ in fake })
        store.sleep = { _ in }
        await store.refresh()
        await store.awaitChecksHydration()
        return try (store, XCTUnwrap(store.prSections.first?.items.first))
    }

    private func fake(actionError: Error? = nil) -> FakeGitHubAPI {
        var fake = FakeGitHubAPI()
        fake.defaultResult = [.stub(id: 1, number: 42)]
        fake.actionError = actionError
        return fake
    }

    func testMergeOutcomeFollowsTheResult() async throws {
        let (store, item) = try await loadedStore(fake())
        XCTAssertFalse(QuickActionOutcome.didMerge(item, in: store), "nothing merged yet")
        await store.merge(item, method: .squash)
        XCTAssertTrue(QuickActionOutcome.didMerge(item, in: store))
    }

    func testFailedMergeIsNotASuccess() async throws {
        let (store, item) = try await loadedStore(fake(actionError: Boom()))
        await store.merge(item, method: .squash)
        XCTAssertFalse(QuickActionOutcome.didMerge(item, in: store))
    }

    func testApproveOutcomeFollowsTheResult() async throws {
        var approving = fake()
        let (store, item) = try await loadedStore(approving)
        XCTAssertFalse(QuickActionOutcome.didApprove(item, in: store), "nothing approved yet")
        approving.reviewsResult = [.stub(login: "octocat", state: "APPROVED")]
        store.makeAPI = { [approving] _, _ in approving }
        await store.approve(item)
        XCTAssertTrue(QuickActionOutcome.didApprove(item, in: store))
    }

    func testFailedApproveIsNotASuccess() async throws {
        let (store, item) = try await loadedStore(fake(actionError: Boom()))
        await store.approve(item)
        XCTAssertFalse(QuickActionOutcome.didApprove(item, in: store))
    }

    /// Without a token nothing is sent, and the account is flagged for a reconnect.
    func testActionWithoutATokenIsNotASuccess() async throws {
        let (store, item) = try await loadedStore(fake())
        store.tokenForAccount = { _ in nil }
        await store.merge(item, method: .merge)
        await store.approve(item)
        XCTAssertTrue(store.sessionExpired)
        XCTAssertFalse(QuickActionOutcome.didMerge(item, in: store))
        XCTAssertFalse(QuickActionOutcome.didApprove(item, in: store))
    }
}
