import SwiftUI
import XCTest
@testable import gbar

/// Whose token a reconnect may store, and which OAuth app it runs against.
@MainActor
final class AppStoreReconnectTests: XCTestCase {
    private func makeAccount(
        _ login: String,
        host: String = "https://api.github.com",
        clientID: String? = nil
    ) throws
    -> Account {
        try Account(
            login: login,
            avatarURL: nil,
            kind: .oauth,
            apiBaseURL: XCTUnwrap(URL(string: host)),
            oauthClientID: clientID
        )
    }

    /// A store over `accounts`, each holding an old token, whose API answers `currentUser` with
    /// `signedInAs` — the GitHub login the browser is signed in with.
    private func makeStore(
        accounts: [Account],
        signedInAs login: String,
        clientIDs: ClientIDLog = ClientIDLog()
    ) throws
    -> (AppStore, TokenVault) {
        var fake = FakeGitHubAPI()
        fake.currentUserResult = GitHubUser(login: login, avatarURL: nil)
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        let store = AppStore(apiBaseURL: url, accounts: accounts, makeAPI: { [fake] _, _ in fake })
        let vault = TokenVault()
        for account in accounts {
            vault.set("old-token", for: account)
        }
        store.useFakeAuth(vault: vault, clientIDs: clientIDs)
        store.oauthClientID = "global-client-id"
        return (store, vault)
    }

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    // MARK: - Identity

    /// The browser may be signed in as somebody else. That token must not land in this account's
    /// slot, or gbar would show and merge as the wrong user.
    func testReconnectRefusesAnotherUsersToken() async throws {
        let alice = try makeAccount("alice")
        let (store, vault) = try makeStore(accounts: [alice], signedInAs: "bob")
        store.markSessionExpired(accountID: alice.id)
        MockURLProtocol.stubDeviceFlow()

        await store.reconnect(openURL: { _ in })

        XCTAssertEqual(vault.get(alice), "old-token")
        XCTAssertEqual(store.expiredAccount?.login, "alice")
        guard case let .failed(message) = store.reauthStatus else {
            return XCTFail("expected a failed reconnect, got \(store.reauthStatus)")
        }
        XCTAssertTrue(message.contains("alice") && message.contains("bob"), "names both logins: \(message)")
    }

    /// GitHub logins are case-insensitive, so a different spelling is still the same user.
    func testReconnectAcceptsSameLoginInOtherCase() async throws {
        let alice = try makeAccount("alice")
        let (store, vault) = try makeStore(accounts: [alice], signedInAs: "Alice")
        store.markSessionExpired(accountID: alice.id)
        MockURLProtocol.stubDeviceFlow()

        await store.reconnect(openURL: { _ in })

        XCTAssertEqual(vault.get(alice), "gho_new")
        XCTAssertFalse(store.sessionExpired)
    }

    /// Removing the account while the browser is still open must not leave its token behind.
    func testReconnectStoresNothingForARemovedAccount() async throws {
        let alice = try makeAccount("alice")
        let bob = try makeAccount("bob")
        let (store, vault) = try makeStore(accounts: [alice, bob], signedInAs: "alice")
        store.markSessionExpired(accountID: alice.id)
        MockURLProtocol.stubDeviceFlow()

        await store.reconnect(openURL: { _ in store.removeAccount(id: alice.id) })

        XCTAssertNil(vault.get(alice))
        XCTAssertEqual(store.accounts.map(\.login), ["bob"])
        XCTAssertEqual(store.reauthStatus, .idle)
    }

    // MARK: - Cancel

    private static let pending = #"{"error": "authorization_pending"}"#

    private func isWaitingForTheBrowser(_ store: AppStore) -> Bool {
        if case .awaitingAuthorization = store.reauthStatus { true } else { false }
    }

    func testCancelledReconnectChangesNothing() async throws {
        let alice = try makeAccount("alice")
        let (store, vault) = try makeStore(accounts: [alice], signedInAs: "alice")
        store.markSessionExpired(accountID: alice.id)
        MockURLProtocol.stubDeviceFlow(tokenJSON: Self.pending)
        store.startReconnect(accountID: alice.id, openURL: OpenURLAction { _ in .handled })
        try await eventually { self.isWaitingForTheBrowser(store) }
        XCTAssertEqual(store.reconnectHost, "github.com")
        let run = store.reconnectTask

        store.cancelReconnect()
        // The user approves in the browser after all.
        MockURLProtocol.stubDeviceFlow()
        await run?.value

        XCTAssertEqual(vault.get(alice), "old-token")
        XCTAssertEqual(store.reauthStatus, .idle)
        XCTAssertTrue(store.sessionExpired)
    }

    /// The cancelled run ends with an error of its own, which must not land on the next one.
    func testCancelledReconnectLeavesTheNextOneAlone() async throws {
        let alice = try makeAccount("alice")
        let (store, vault) = try makeStore(accounts: [alice], signedInAs: "alice")
        store.markSessionExpired(accountID: alice.id)
        MockURLProtocol.stubDeviceFlow(tokenJSON: Self.pending)
        let openURL = OpenURLAction { _ in .handled }
        store.startReconnect(accountID: alice.id, openURL: openURL)
        try await eventually { self.isWaitingForTheBrowser(store) }
        let first = store.reconnectTask
        store.cancelReconnect()

        MockURLProtocol.stubDeviceFlow()
        store.startReconnect(accountID: alice.id, openURL: openURL)
        await first?.value
        XCTAssertTrue(store.isReconnecting, "got \(store.reauthStatus)")
        await store.reconnectTask?.value

        XCTAssertEqual(vault.get(alice), "gho_new")
        XCTAssertFalse(store.sessionExpired)
    }

    /// The task itself has to end: left alone it goes on asking GitHub until the code expires.
    func testALeavingAccountStopsItsReconnect() async throws {
        for leave in [{ $0.signOutAll() }, { $0.removeAccount(id: "alice") }] as [(AppStore) -> Void] {
            let alice = try makeAccount("alice")
            let bob = try makeAccount("bob")
            let (store, vault) = try makeStore(accounts: [alice, bob], signedInAs: "alice")
            store.markSessionExpired(accountID: alice.id)
            MockURLProtocol.stubDeviceFlow(tokenJSON: #"{"error": "authorization_pending"}"#)
            store.startReconnect(accountID: alice.id, openURL: OpenURLAction { _ in .handled })
            try await eventually { store.reauthStatus == .awaitingAuthorization(code: "ABCD-1234") }
            let run = try XCTUnwrap(store.reconnectTask)

            leave(store)

            XCTAssertTrue(run.isCancelled)
            XCTAssertEqual(store.reauthStatus, .idle)
            await run.value
            XCTAssertNil(vault.get(alice))
        }
    }

    /// The menu offers this reconnect too, and it has no API base URL or "Advanced" to go to.
    func testAReconnectErrorDoesNotPointAtTheSignInForm() async throws {
        let alice = try makeAccount("alice")
        for status in [404, 401] {
            let (store, _) = try makeStore(accounts: [alice], signedInAs: "alice")
            store.markSessionExpired(accountID: alice.id)
            MockURLProtocol.refuseDeviceCode(status: status)

            await store.reconnect(openURL: { _ in })

            guard case let .failed(message) = store.reauthStatus else {
                return XCTFail("got \(store.reauthStatus)")
            }
            XCTAssertFalse(message.contains("Advanced") || message.contains("API base URL"), message)
            if status == 404 { XCTAssertTrue(message.contains("Settings"), message) }
        }
    }

    // MARK: - Client ID per account

    func testReconnectUsesTheAccountsOwnClientID() async throws {
        let work = try makeAccount("alice", host: "https://ghe.example.com/api/v3", clientID: "ghe-client-id")
        let log = ClientIDLog()
        let (store, _) = try makeStore(accounts: [work], signedInAs: "alice", clientIDs: log)
        store.markSessionExpired(accountID: work.id)
        MockURLProtocol.stubDeviceFlow()

        await store.reconnect(openURL: { _ in })

        XCTAssertEqual(log.ids, ["ghe-client-id"])
    }

    func testOwnClientIDIsEnoughToReconnect() throws {
        let work = try makeAccount("alice", clientID: "ghe-client-id")
        let (store, _) = try makeStore(accounts: [work], signedInAs: "alice")
        store.oauthClientID = ""
        store.markSessionExpired(accountID: work.id)

        XCTAssertTrue(store.canReconnect)
    }

    /// An account saved before the ID was stored falls back to the global one, and remembers it
    /// once it worked.
    func testReconnectRecordsTheFallbackClientID() async throws {
        let alice = try makeAccount("alice")
        let log = ClientIDLog()
        let (store, _) = try makeStore(accounts: [alice], signedInAs: "alice", clientIDs: log)
        store.markSessionExpired(accountID: alice.id)
        MockURLProtocol.stubDeviceFlow()

        await store.reconnect(openURL: { _ in })

        XCTAssertEqual(log.ids, ["global-client-id"])
        XCTAssertEqual(store.accounts.first?.oauthClientID, "global-client-id")
    }

    func testDeviceFlowSignInRecordsItsClientID() async throws {
        let (store, _) = try makeStore(accounts: [], signedInAs: "alice")
        MockURLProtocol.stubDeviceFlow()

        try await store.addAccountViaDeviceFlow(
            clientID: "ghe-client-id",
            apiBaseURL: XCTUnwrap(URL(string: "https://ghe.example.com/api/v3")),
            openURL: { _ in },
            onUserCode: { _ in }
        )

        XCTAssertEqual(store.accounts.first?.oauthClientID, "ghe-client-id")
    }

    /// Accounts persisted by an older build have no client ID and must still decode.
    func testAccountsWithoutClientIDStillDecode() {
        let json = #"[{"login":"alice","kind":"oauth","apiBaseURL":"https://api.github.com"}]"#

        let decoded = AppStore.decodePersistedAccounts(from: Data(json.utf8))

        XCTAssertEqual(decoded.map(\.login), ["alice"])
        XCTAssertNil(decoded.first?.oauthClientID)
    }
}
