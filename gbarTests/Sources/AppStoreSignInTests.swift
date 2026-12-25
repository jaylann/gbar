import XCTest
@testable import gbar

/// Adding an account runs in the store: it says how far it is, and it can be called off at any point
/// and then stays off.
@MainActor
final class AppStoreSignInTests: XCTestCase {
    private let github = URL(string: "https://api.github.com") ?? URL(fileURLWithPath: "/")
    private let enterprise = URL(string: "https://ghe.example.com/api/v3") ?? URL(fileURLWithPath: "/")
    private static let pending = #"{"error": "authorization_pending"}"#

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    private func makeStore(_ fake: FakeGitHubAPI = FakeGitHubAPI()) -> AppStore {
        let store = AppStore(apiBaseURL: github, accounts: [], makeAPI: { [fake] _, _ in fake })
        store.useFakeAuth(vault: TokenVault())
        return store
    }

    private func signIn(_ store: AppStore, at url: URL? = nil, remembersClientID: Bool = false) {
        store.signIn(
            clientID: "typed-id", remembersClientID: remembersClientID, apiBaseURL: url ?? github, openURL: { _ in }
        )
    }

    // MARK: Status

    func testSignInShowsTheCodeAndThenTheAccount() async throws {
        let store = makeStore()
        MockURLProtocol.stubDeviceFlow(tokenJSON: Self.pending)
        signIn(store, at: enterprise)
        XCTAssertEqual(store.signInStatus, .requestingCode)
        let waiting = SignInStatus.awaitingAuthorization(code: "ABCD-1234", apiBaseURL: enterprise)
        try await eventually { store.signInStatus == waiting }
        XCTAssertTrue(store.accounts.isEmpty)

        MockURLProtocol.stubDeviceFlow()
        await store.signInTask?.value

        XCTAssertEqual(store.signInStatus, .succeeded(login: "octocat"))
        XCTAssertEqual(store.accounts.map(\.apiBaseURL), [enterprise])
    }

    func testAFailedSignInNamesItsHost() async {
        let store = makeStore()
        MockURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        signIn(store, at: enterprise)
        await store.signInTask?.value

        guard case let .failed(message) = store.signInStatus else {
            return XCTFail("got \(store.signInStatus)")
        }
        XCTAssertTrue(message.contains("ghe.example.com"), message)
    }

    func testATokenIsTrimmedAndChecked() async {
        let store = makeStore()
        store.addToken("  ghp_pasted\n", apiBaseURL: github)
        XCTAssertEqual(store.signInStatus, .checkingToken)
        await store.signInTask?.value

        XCTAssertEqual(store.signInStatus, .succeeded(login: "octocat"))
        XCTAssertEqual(store.accounts.first.flatMap(store.tokenForAccount), "ghp_pasted")
        XCTAssertEqual(store.accounts.first?.kind, .personalAccessToken)
    }

    func testARejectedTokenAddsNothing() async {
        let store = makeStore(FakeGitHubAPI(error: GitHubClient.ClientError.http(401)))
        store.addToken("bad", apiBaseURL: github)
        await store.signInTask?.value

        guard case .failed = store.signInStatus else { return XCTFail("got \(store.signInStatus)") }
        XCTAssertTrue(store.accounts.isEmpty)
    }

    /// Two at once would share one status, and one Cancel.
    func testOnlyOneSignInRunsAtATime() async throws {
        let store = makeStore()
        MockURLProtocol.stubDeviceFlow(tokenJSON: Self.pending)
        signIn(store)
        try await eventually { store.signInStatus.isCancellable && store.signInStatus != .requestingCode }

        store.addToken("ghp_pasted", apiBaseURL: github)

        XCTAssertTrue(store.signInStatus.isCancellable, "got \(store.signInStatus)")
        store.cancelSignIn()
    }

    func testATypedClientIDIsOnlyRememberedOnceItWorked() async {
        let store = makeStore()
        MockURLProtocol.stubDeviceFlow(tokenJSON: #"{"error": "access_denied"}"#)
        signIn(store, remembersClientID: true)
        await store.signInTask?.value
        XCTAssertEqual(store.oauthClientID, "")

        MockURLProtocol.stubDeviceFlow()
        signIn(store, remembersClientID: true)
        await store.signInTask?.value
        XCTAssertEqual(store.oauthClientID, "typed-id")
    }

    // MARK: What it says at the end

    /// "Connected @…" is about the account that was added, not about whichever comes last.
    func testAnAccountRemovedWhileItLoadsIsNotAnnounced() async {
        let other = Account(login: "monalisa", avatarURL: nil, kind: .oauth, apiBaseURL: github)
        for others in [[], [other]] {
            let removal = StoreBox()
            var fake = FakeGitHubAPI()
            fake.duringSearch = { await removal.remove("octocat") }
            let store = AppStore(apiBaseURL: github, accounts: others, makeAPI: { [fake] _, _ in fake })
            store.useFakeAuth(vault: TokenVault())
            removal.store = store

            store.addToken("ghp_pasted", apiBaseURL: github)
            await store.signInTask?.value

            XCTAssertEqual(store.accounts, others)
            XCTAssertEqual(store.signInStatus, .idle)
        }
    }

    private func failure(_ store: AppStore) async throws -> String {
        await store.signInTask?.value
        guard case let .failed(message) = store.signInStatus else {
            XCTFail("got \(store.signInStatus)")
            return ""
        }
        return message
    }

    func testAnUnknownClientIDSaysSo() async throws {
        let store = makeStore()
        MockURLProtocol.refuseDeviceCode(status: 404)
        signIn(store)

        let message = try await failure(store)
        XCTAssertTrue(message.contains("client ID"), message)
        XCTAssertFalse(message.contains("API base URL"), message)
    }

    /// A wrong host is the other 404, and that one is about the API base URL.
    func testAWrongHostStillPointsAtTheBaseURL() async throws {
        let store = makeStore(FakeGitHubAPI(error: GitHubClient.ClientError.http(404)))
        store.addToken("ghp_pasted", apiBaseURL: enterprise)

        let message = try await failure(store)
        XCTAssertTrue(message.contains("API base URL"), message)
    }

    /// Nothing tries a sign-in again on its own.
    func testARateLimitedSignInPromisesNoRetry() async throws {
        for until in [nil, Date(timeIntervalSinceNow: 600)] {
            let store = makeStore(FakeGitHubAPI(error: GitHubClient.ClientError.rateLimited(until: until)))
            store.addToken("ghp_pasted", apiBaseURL: github)

            let message = try await failure(store)
            XCTAssertTrue(message.contains("Rate limited") && message.contains("Try again"), message)
            XCTAssertFalse(message.contains("retrying"), message)
        }
    }

    // MARK: Cancel

    func testSigningOutOfAllStopsASignIn() async throws {
        let store = makeStore()
        MockURLProtocol.stubDeviceFlow(tokenJSON: Self.pending)
        signIn(store)
        try await eventually { store.signInStatus != .requestingCode }
        let run = store.signInTask

        store.signOutAll()
        XCTAssertEqual(store.signInStatus, .idle)
        MockURLProtocol.stubDeviceFlow() // approved in the browser after all
        await run?.value

        XCTAssertTrue(store.accounts.isEmpty)
    }

    func testCancellingWhileTheBrowserIsOpenAddsNoAccount() async throws {
        let store = makeStore()
        MockURLProtocol.stubDeviceFlow(tokenJSON: Self.pending)
        signIn(store)
        try await eventually { store.signInStatus != .requestingCode }
        let run = store.signInTask

        store.cancelSignIn()
        XCTAssertEqual(store.signInStatus, .idle)
        // The user approves in the browser after all.
        MockURLProtocol.stubDeviceFlow()
        await run?.value

        XCTAssertTrue(store.accounts.isEmpty)
        XCTAssertEqual(store.signInStatus, .idle, "the cancelled run must not report its own end")
    }

    /// "Access token" is what people reach for when the browser way doesn't work.
    func testATokenCanBeAddedRightAfterCancelling() async throws {
        let store = makeStore()
        MockURLProtocol.stubDeviceFlow(tokenJSON: Self.pending)
        signIn(store)
        try await eventually { store.signInStatus != .requestingCode }
        let run = store.signInTask
        store.cancelSignIn()

        store.addToken("ghp_pasted", apiBaseURL: github)
        await run?.value
        await store.signInTask?.value

        XCTAssertEqual(store.signInStatus, .succeeded(login: "octocat"))
        XCTAssertEqual(store.accounts.map(\.kind), [.personalAccessToken])
    }

    /// The narrow gap: GitHub has just confirmed the token when the user cancels.
    func testCancellingDuringTheLastCheckAddsNoAccount() async {
        let flow = TaskBox()
        var fake = FakeGitHubAPI()
        fake.duringCurrentUser = { await flow.cancel() }
        let store = makeStore(fake)
        MockURLProtocol.stubDeviceFlow()

        flow.task = Task {
            _ = try? await store.addAccountViaDeviceFlow(
                clientID: "client-id", apiBaseURL: github, openURL: { _ in }, onUserCode: { _ in }
            )
        }
        await flow.task?.value

        XCTAssertTrue(store.accounts.isEmpty)
        XCTAssertFalse(store.isSignedIn)
    }

    // MARK: Notification permission

    /// At first launch there is nothing to notify about yet, so the question would come out of nowhere.
    func testPermissionIsAskedForAfterTheFirstAccountOnly() async {
        let store = makeStore()
        let spy = SpyNotifier()
        spy.stubbedAuthStatus = .notDetermined
        store.notifier = spy

        await store.requestNotificationAuthorizationIfNeeded() // what the launch does
        XCTAssertEqual(spy.authorizationRequests, 0)

        store.addToken("ghp_pasted", apiBaseURL: github)
        await store.signInTask?.value
        XCTAssertEqual(spy.authorizationRequests, 1)

        spy.stubbedAuthStatus = .denied // the user's answer
        store.addToken("ghp_other", apiBaseURL: github)
        await store.signInTask?.value
        await store.requestNotificationAuthorizationIfNeeded()
        XCTAssertEqual(spy.authorizationRequests, 1)
    }

    /// Someone who already has accounts and was never asked is asked at the next launch.
    func testAnExistingUserIsStillAskedOnce() async {
        let account = Account(login: "octocat", avatarURL: nil, kind: .oauth, apiBaseURL: github)
        let store = AppStore(apiBaseURL: github, accounts: [account], makeAPI: { _, _ in FakeGitHubAPI() })
        let spy = SpyNotifier()
        spy.stubbedAuthStatus = .notDetermined
        store.notifier = spy

        await store.requestNotificationAuthorizationIfNeeded()

        XCTAssertEqual(spy.authorizationRequests, 1)
    }
}

/// Lets a fake change the store that is calling it.
@MainActor
private final class StoreBox {
    weak var store: AppStore?

    func remove(_ id: Account.ID) {
        store?.removeAccount(id: id)
    }
}

/// Lets a fake cancel the task that is calling it.
@MainActor
private final class TaskBox {
    var task: Task<Void, Never>?

    func cancel() {
        task?.cancel()
    }
}
