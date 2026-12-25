import Foundation

/// Adding an account: the browser sign-in (device flow) or a pasted token, one at a time. Owned by
/// the store rather than by `AccountsPane`, so a sign-in keeps going, and keeps showing how far it
/// is, when the Settings window closes — mirrors `AppStore+Reauth`, which runs the same dance to
/// replace an expired token in place.
extension AppStore {
    // MARK: Start and cancel

    /// Sign in through the browser. `remembersClientID` keeps a client ID the user typed for later
    /// reconnects, but only once it has worked. No-op while another sign-in runs.
    func signIn(
        clientID: String,
        remembersClientID: Bool,
        apiBaseURL: URL,
        openURL: @escaping @MainActor (URL) -> Void
    ) {
        runSignIn(from: .requestingCode, apiBaseURL: apiBaseURL) { [self] in
            let account = try await addAccountViaDeviceFlow(
                clientID: clientID,
                apiBaseURL: apiBaseURL,
                openURL: openURL,
                onUserCode: { signInStatus = .awaitingAuthorization(code: $0, apiBaseURL: apiBaseURL) },
                onAuthorized: { signInStatus = .finishing }
            )
            if remembersClientID { oauthClientID = clientID }
            return account
        }
    }

    /// Check a pasted token and add its account. No-op while another sign-in runs.
    func addToken(_ token: String, apiBaseURL: URL) {
        // Trim so a token copied with a trailing newline/spaces doesn't get rejected as invalid.
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        runSignIn(from: .checkingToken, apiBaseURL: apiBaseURL) { [self] in
            try await addAccount(token: trimmed, kind: .personalAccessToken, apiBaseURL: apiBaseURL)
        }
    }

    /// Stop a sign-in and forget how the last one ended. Whatever GitHub still answers is dropped, so
    /// no account shows up later. One that has already been added stays.
    func cancelSignIn() {
        signInTask?.cancel()
        signInTask = nil
        signInStatus = .idle
    }

    private func runSignIn(
        from firstStep: SignInStatus,
        apiBaseURL: URL,
        _ add: @escaping @MainActor () async throws -> Account
    ) {
        guard !signInStatus.isWorking else { return }
        signInStatus = firstStep
        signInTask = Task {
            do {
                let added = try await add()
                guard !Task.isCancelled else { return }
                // Removed again while it was loading: then there is nothing to announce.
                let isConnected = accounts.contains(where: added.isSameIdentity)
                signInStatus = isConnected ? .succeeded(login: added.login) : .idle
                await requestNotificationAuthorizationIfNeeded()
            } catch {
                // Cancelled: the status already belongs to whatever came after.
                guard !Task.isCancelled else { return }
                Log.auth.error("sign-in failed: \(error.localizedDescription, privacy: .public)")
                signInStatus = .failed(AuthErrorCopy.message(for: error, during: .signIn, at: apiBaseURL))
            }
        }
    }

    // MARK: Device flow

    /// Run the full device flow for a **new** account against `apiBaseURL`'s web host:
    /// request a device code, surface it via `onUserCode` (the pane renders it as a copyable
    /// card), open the verification page via the injected `openURL`, poll until the user
    /// authorizes, then register the account through `addAccount(token:kind:apiBaseURL:)`.
    /// Failures are thrown for the caller to translate (`AuthErrorCopy`).
    @discardableResult
    func addAccountViaDeviceFlow(
        clientID: String,
        apiBaseURL: URL,
        openURL: (URL) -> Void,
        onUserCode: (String) -> Void,
        onAuthorized: () -> Void = {}
    ) async throws
        -> Account
    {
        let client = makeDeviceFlowClient(clientID, AppConfig.webBaseURL(forAPI: apiBaseURL))
        let code = try await client.requestDeviceCode(scopes: DeviceFlowClient.defaultScopes)
        // Cancelled while asking: don't send the user to the browser for nothing.
        try Task.checkCancellation()
        onUserCode(code.userCode)
        // `verificationUri` is host-returned (semi-trusted on Enterprise) — gate it through the
        // same http(s) allowlist as every other host URL before opening it.
        if let url = WebLink.parse(code.verificationUri) { openURL(url) }
        let token = try await client.pollForToken(code)
        try Task.checkCancellation()
        onAuthorized()
        return try await addAccount(token: token, kind: .oauth, apiBaseURL: apiBaseURL, oauthClientID: clientID)
    }

    // MARK: Notification permission

    /// Ask macOS for permission to post banners once there is an account to report on. It only asks
    /// a user who was never asked, so this is safe to call at every launch and after every sign-in.
    func requestNotificationAuthorizationIfNeeded() async {
        guard isSignedIn else { return }
        await refreshNotificationAuthStatus()
        if notificationAuthStatus == .notDetermined { await requestNotificationAuthorization() }
    }
}

/// Where adding an account stands (see `AppStore.signInStatus`).
enum SignInStatus: Equatable {
    case idle
    /// Asking GitHub for a device code.
    case requestingCode
    /// Waiting for the user to enter `code` on the host's website and approve.
    case awaitingAuthorization(code: String, apiBaseURL: URL)
    /// Checking a pasted token.
    case checkingToken
    /// The browser sign-in went through; the account is being added and loaded.
    case finishing
    /// Carries a message ready to show.
    case failed(String)
    case succeeded(login: String)

    var isWorking: Bool {
        switch self {
        case .awaitingAuthorization,
             .checkingToken,
             .finishing,
             .requestingCode: true
        case .failed,
             .idle,
             .succeeded: false
        }
    }

    /// Whether the user can still call it off: while the browser side is open.
    var isCancellable: Bool {
        switch self {
        case .awaitingAuthorization,
             .requestingCode: true
        default: false
        }
    }
}
