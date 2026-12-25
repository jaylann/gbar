import Foundation

/// Per-account session expiry and recovery: which accounts have lost theirs, whether they can
/// reconnect, and the in-place `reconnect(accountID:openURL:)`. Kept in an extension so `AppStore`'s
/// main body stays within SwiftLint's `type_body_length`; the stored state (`expiredAccountIDs`,
/// `reauthStatus`, `reauthAccountID`) lives on the main type.
extension AppStore {
    // MARK: What views read

    /// Whether any connected account has lost its session.
    var sessionExpired: Bool {
        expiredAccount != nil
    }

    /// The account to offer a reconnect for: the first expired one, in account order. Several can
    /// be expired at once; the next one takes over once this one is back.
    var expiredAccount: Account? {
        accounts.first { expiredAccountIDs.contains($0.id) }
    }

    var expiredAccountID: Account.ID? {
        expiredAccount?.id
    }

    func isSessionExpired(_ account: Account) -> Bool {
        expiredAccountIDs.contains(account.id)
    }

    /// Whether `expiredAccount` can be recovered *in place* (see `canReconnect(_:)`).
    var canReconnect: Bool {
        guard let account = expiredAccount else { return false }
        return canReconnect(account)
    }

    /// Whether an account can be recovered *in place* via the device flow: only when it was signed
    /// in with OAuth and we still know its client ID. A PAT account (or a self-host build with no
    /// stored client ID) can't reconnect this way and must be added again in Settings.
    func canReconnect(_ account: Account) -> Bool {
        reconnectClientID(for: account) != nil
    }

    /// Whether a reconnect is under way. One runs at a time, so views disable the others meanwhile.
    var isReconnecting: Bool {
        switch reauthStatus {
        case .awaitingAuthorization,
             .finishing,
             .starting: true
        case .failed,
             .idle: false
        }
    }

    // MARK: Expiry

    /// Flag one account's session as expired and say so — used by user actions on a 401 or a missing
    /// token, so the reconnect prompt shows up right away, matching the refresh path.
    func markSessionExpired(accountID: Account.ID) {
        expiredAccountIDs.insert(accountID)
        lastErrorMessage = AuthErrorCopy.sessionExpired
    }

    /// The account was removed or signed in anew: its old session, and a reconnect still waiting to
    /// renew it, are history. Other accounts keep theirs.
    func forgetExpiry(of accountID: Account.ID) {
        expiredAccountIDs.remove(accountID)
        if reauthAccountID == accountID { endReconnect() }
        if !sessionExpired, lastErrorMessage == AuthErrorCopy.sessionExpired { lastErrorMessage = nil }
    }

    /// Drop the outcome of a failed reconnect once its account works again some other way.
    func settleFailedReconnect() {
        guard case .failed = reauthStatus, let id = reauthAccountID, !expiredAccountIDs.contains(id) else { return }
        endReconnect()
    }

    /// Stop waiting for the browser; the account stays expired. Whatever GitHub still answers is
    /// dropped. Once the new token is stored there is nothing left to cancel.
    func cancelReconnect() {
        guard isReconnecting, reauthStatus != .finishing else { return }
        endReconnect()
    }

    /// End the reconnect, running or failed, and stop asking GitHub about it.
    func endReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reauthStatus = .idle
        reauthAccountID = nil
    }

    /// Whether a running `reconnect` still has a say: it wasn't cancelled, and nothing took its place
    /// while it waited for GitHub.
    private func isCurrentReconnect(of account: Account) -> Bool {
        !Task.isCancelled && reauthAccountID == account.id
    }

    // MARK: Reconnect

    /// The OAuth app to reconnect an account through: the one it signed in with, or the last one
    /// used anywhere for an account saved before that was recorded. nil when a reconnect isn't
    /// possible (a PAT account, or no client ID at all).
    private func reconnectClientID(for account: Account) -> String? {
        guard account.kind == .oauth else { return nil }
        let clientID = account.oauthClientID ?? oauthClientID
        return clientID.isEmpty ? nil : clientID
    }

    /// Re-run the device flow to replace an expired **OAuth** account's token *in place*,
    /// preserving its identity: the fresh token is written back into the same Keychain slot
    /// (keyed by the account's `login`), so its metadata, filters, and notification baselines all
    /// carry over. `accountID` picks one of several expired accounts; nil takes `expiredAccount`.
    /// Opens the verification URL via the injected `openURL` (kept in the view layer so the store
    /// stays UI-framework-light) and publishes progress through `reauthStatus` and
    /// `reauthAccountID`, so the menu and Settings can both show the user code and the outcome.
    ///
    /// No-op while another reconnect runs (a rapid double-tap can enqueue two before the button is
    /// gone), and when `canReconnect` is false (PAT account, or no stored client ID) — the caller
    /// should route those to Settings instead. Device-flow tokens have no refresh token, so this
    /// is a genuine re-auth, not a silent refresh (see `ReauthStatus`).
    func reconnect(accountID: Account.ID? = nil, openURL: (URL) -> Void) async {
        guard !isReconnecting,
              let account = accounts.first(where: { $0.id == accountID ?? expiredAccountID }),
              let clientID = reconnectClientID(for: account)
        else { return }
        reauthAccountID = account.id
        reauthStatus = .starting
        do {
            let token = try await reauthorize(account, clientID: clientID, openURL: openURL)
            // The user can remove the account, or add it again with another token, while the browser
            // is open. Storing this one then would leave a live credential behind that nothing
            // shows, or replace the newer one.
            guard isCurrentReconnect(of: account), accounts.contains(where: account.isSameIdentity) else { return }
            try storeToken(token, account.keychainKey)
            recordOAuthClientID(clientID, for: account.id)
            expiredAccountIDs.remove(account.id)
            reauthStatus = .finishing
            // Force a fresh refresh so the error/expired state is recomputed from the just-stored
            // token — coalescing onto an in-flight poll run (built from the old, expired token)
            // would leave the account marked expired and the Reconnect prompt showing. #10.
            await refresh(force: true)
            if reauthAccountID == account.id { endReconnect() }
        } catch {
            guard isCurrentReconnect(of: account) else { return }
            Log.auth.error("reconnect failed: \(error.localizedDescription, privacy: .public)")
            reauthStatus = .failed(AuthErrorCopy.message(for: error, during: .reconnect, at: account.apiBaseURL))
        }
    }

    /// Run the device flow for `account` and return the new token, once it's proved to be that
    /// account's own. The flow only proves the token is valid: the browser may be signed in to
    /// GitHub as somebody else, whose token would then show, approve, and merge as them here.
    private func reauthorize(
        _ account: Account,
        clientID: String,
        openURL: (URL) -> Void
    ) async throws
    -> String {
        // Fresh local actor for the async calls (Sendable) — its host is this account's own
        // web host, so an Enterprise account reconnects against its own instance.
        let client = makeDeviceFlowClient(clientID, AppConfig.webBaseURL(forAPI: account.apiBaseURL))
        let code = try await client.requestDeviceCode(scopes: DeviceFlowClient.defaultScopes)
        // Gone since we asked for the code: don't send the user to the browser for nothing.
        guard isCurrentReconnect(of: account) else { throw CancellationError() }
        reauthStatus = .awaitingAuthorization(code: code.userCode)
        // Host-returned URL — apply the same http(s) allowlist as every other host link.
        if let url = WebLink.parse(code.verificationUri) { openURL(url) }
        let token = try await client.pollForToken(code)
        let login = try await makeAPI(account.apiBaseURL, token).currentUser().login
        guard login.caseInsensitiveCompare(account.login) == .orderedSame else {
            throw LoginMismatch(expected: account.login, actual: login)
        }
        return token
    }
}
