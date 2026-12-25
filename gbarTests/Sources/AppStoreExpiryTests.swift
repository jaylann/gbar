import XCTest
@testable import gbar

/// Which accounts count as expired, and what happens when one of them reconnects.
@MainActor
final class AppStoreExpiryTests: XCTestCase {
    private func makeAccount(_ login: String, host: String = "https://api.github.com") throws -> Account {
        try Account(login: login, avatarURL: nil, kind: .oauth, apiBaseURL: XCTUnwrap(URL(string: host)))
    }

    /// A store whose accounts all have a token in `vault`.
    private func makeStore(api: FakeGitHubAPI, accounts: [Account]) throws -> (AppStore, TokenVault) {
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        let store = AppStore(apiBaseURL: url, accounts: accounts, makeAPI: { [api] _, _ in api })
        let vault = TokenVault()
        for account in accounts {
            vault.set("token", for: account)
        }
        store.useFakeAuth(vault: vault)
        store.oauthClientID = "client-id"
        return (store, vault)
    }

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    // MARK: - Missing token

    /// The account list survives a move to a new Mac, the token doesn't. That used to look like an
    /// empty inbox.
    func testMissingTokenIsAnExpiredSession() async throws {
        let alice = try makeAccount("alice")
        var fake = FakeGitHubAPI()
        fake.defaultResult = [.stub(id: 1, number: 1)]
        let (store, vault) = try makeStore(api: fake, accounts: [alice])
        await store.refresh()

        vault.set(nil, for: alice)
        await store.refresh()

        XCTAssertEqual(store.expiredAccountIDs, ["alice"])
        XCTAssertNotNil(store.lastErrorMessage)
        XCTAssertTrue(store.canReconnect)
        XCTAssertFalse(store.sections.flatMap(\.items).isEmpty, "its rows stay")
    }

    func testMissingTokenDoesNotStopTheOtherAccounts() async throws {
        let alice = try makeAccount("alice")
        let bob = try makeAccount("bob")
        var fake = FakeGitHubAPI()
        fake.defaultResult = [.stub(id: 1, number: 1)]
        let (store, vault) = try makeStore(api: fake, accounts: [alice, bob])
        vault.set(nil, for: alice)

        await store.refresh()

        XCTAssertEqual(store.expiredAccountIDs, ["alice"])
        XCTAssertEqual(Set(store.sections.flatMap(\.items).map(\.account.login)), ["bob"])
    }

    func testActionsWithoutATokenAskForAReconnect() async throws {
        let alice = try makeAccount("alice")
        var fake = FakeGitHubAPI()
        fake.defaultResult = [.stub(id: 1, number: 1)]
        fake.notificationsResult = [.stub(id: "1")]
        let item = AccountItem(account: alice, issue: .stub(id: 1, number: 1))
        let thread = AccountNotification(account: alice, notification: .stub(id: "1"))
        let actions: [(String, @MainActor (AppStore) async -> Void)] = [
            ("approve", { await $0.approve(item) }),
            ("merge", { await $0.merge(item, method: .merge) }),
            ("mark read", { await $0.markRead(thread) }),
            ("mark all read", { await $0.markAllRead() }),
        ]
        for (name, action) in actions {
            let (store, vault) = try makeStore(api: fake, accounts: [alice])
            await store.refresh()
            vault.set(nil, for: alice)

            await action(store)

            XCTAssertEqual(store.expiredAccountIDs, ["alice"], name)
            XCTAssertNotNil(store.lastErrorMessage, name)
        }
        XCTAssertTrue(fake.recorder.approvals.isEmpty)
        XCTAssertTrue(fake.recorder.merges.isEmpty)
        XCTAssertTrue(fake.recorder.markedThreadIDs.isEmpty)
        XCTAssertEqual(fake.recorder.markAllCount, 0)
    }

    // MARK: - Several accounts

    func testEveryExpiredAccountIsMarked() async throws {
        let accounts = try ["alice", "bob"].map { try makeAccount($0) }
        let (store, _) = try makeStore(
            api: FakeGitHubAPI(error: GitHubClient.ClientError.http(401)),
            accounts: accounts
        )

        await store.refresh()

        XCTAssertEqual(store.expiredAccountIDs, ["alice", "bob"])
        XCTAssertEqual(store.expiredAccount?.login, "alice", "the prompt starts with the first")
    }

    func testReconnectTakesTheAccountItWasAskedFor() async throws {
        let alice = try makeAccount("alice")
        let bob = try makeAccount("bob")
        var fake = FakeGitHubAPI()
        fake.currentUserResult = GitHubUser(login: "bob", avatarURL: nil)
        let (store, vault) = try makeStore(api: fake, accounts: [alice, bob])
        store.markSessionExpired(accountID: alice.id)
        store.markSessionExpired(accountID: bob.id)
        XCTAssertEqual(store.expiredAccountIDs, ["alice", "bob"])
        MockURLProtocol.stubDeviceFlow()
        var reconnecting: Account.ID?

        await store.reconnect(accountID: bob.id, openURL: { _ in reconnecting = store.reauthAccountID })

        XCTAssertEqual(reconnecting, "bob")
        XCTAssertEqual(vault.get(bob), "gho_new")
        XCTAssertEqual(vault.get(alice), "token")
        XCTAssertNil(store.reauthAccountID)
        XCTAssertEqual(store.reauthStatus, .idle)
    }

    func testRemovingTheExpiredAccountClearsTheExpiry() throws {
        let alice = try makeAccount("alice")
        let bob = try makeAccount("bob")
        let (store, _) = try makeStore(api: FakeGitHubAPI(), accounts: [alice, bob])
        store.markSessionExpired(accountID: alice.id)

        store.removeAccount(id: alice.id)

        XCTAssertFalse(store.sessionExpired)
        XCTAssertTrue(store.expiredAccountIDs.isEmpty)
        XCTAssertNil(store.lastErrorMessage, "with polling off nothing else would clear the banner")
    }

    // MARK: - Reconnect in progress

    /// The popover closes when the browser opens. Reopening it refreshes, and the code has to still
    /// be there afterwards.
    func testDeviceCodeSurvivesARefresh() async throws {
        let alice = try makeAccount("alice")
        let (store, _) = try makeStore(api: FakeGitHubAPI(error: GitHubClient.ClientError.http(401)), accounts: [alice])
        await store.refresh()
        store.reauthAccountID = alice.id
        store.reauthStatus = .awaitingAuthorization(code: "ABCD-1234")

        await store.refresh()

        XCTAssertEqual(store.reauthStatus, .awaitingAuthorization(code: "ABCD-1234"))
        XCTAssertTrue(store.sessionExpired)
    }

    /// Being offline says nothing about the session, so it doesn't clear the expiry either.
    func testUnreachableHostKeepsTheAccountExpired() async throws {
        let alice = try makeAccount("alice")
        let (store, _) = try makeStore(api: FakeGitHubAPI(error: GitHubClient.ClientError.http(401)), accounts: [alice])
        await store.refresh()

        store.makeAPI = { _, _ in FakeGitHubAPI(error: URLError(.timedOut)) }
        await store.refresh()

        XCTAssertTrue(store.sessionExpired)
    }

    /// A failed attempt is history once the account works again (a Keychain that was only locked).
    func testFailedReconnectIsForgottenOnceTheAccountWorks() async throws {
        let alice = try makeAccount("alice")
        let (store, _) = try makeStore(api: FakeGitHubAPI(), accounts: [alice])
        store.markSessionExpired(accountID: alice.id)
        store.reauthAccountID = alice.id
        store.reauthStatus = .failed("The code expired.")

        await store.refresh()

        XCTAssertEqual(store.reauthStatus, .idle)
        XCTAssertNil(store.reauthAccountID)
    }

    /// Adding the account again with a pasted token ends its reconnect. Approving in the browser
    /// afterwards must not replace the new token.
    func testReaddingTheAccountEndsItsReconnect() async throws {
        let alice = try makeAccount("alice")
        var fake = FakeGitHubAPI()
        fake.currentUserResult = GitHubUser(login: "alice", avatarURL: nil)
        let (store, vault) = try makeStore(api: fake, accounts: [alice])
        store.markSessionExpired(accountID: alice.id)
        MockURLProtocol.stubDeviceFlow()
        var readding: Task<Void, Error>?

        await store.reconnect(openURL: { _ in
            readding = Task {
                try await store.addAccount(token: "pasted", kind: .personalAccessToken, apiBaseURL: alice.apiBaseURL)
            }
        })
        try await XCTUnwrap(readding).value

        XCTAssertEqual(vault.get(alice), "pasted")
        XCTAssertEqual(store.reauthStatus, .idle)
        XCTAssertFalse(store.sessionExpired)
    }
}
