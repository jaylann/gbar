import Foundation

// MARK: - Quick actions

extension AppStore {
    /// The client for something the user does to one account's data. Without a token there is no
    /// session: nil, and the account is flagged for a reconnect just as on a 401, instead of the
    /// action quietly doing nothing.
    ///
    /// Also nil once the account is gone or its login belongs to another host. A view can hold on to
    /// one of its rows for a moment longer, and tokens are stored by login: this one would go to the
    /// wrong host.
    ///
    /// Every action starts here, so this is also where the error of the one before it goes.
    func actionAPI(for account: Account) -> GitHubAPI? {
        actionError = nil
        guard accounts.contains(where: account.isSameIdentity) else { return nil }
        guard let token = tokenForAccount(account) else {
            markSessionExpired(accountID: account.id)
            return nil
        }
        return makeAPI(account.apiBaseURL, token)
    }

    /// A client for every account that has a token, for a refresh. One without is missing here.
    func currentAPIs() -> [Account.ID: GitHubAPI] {
        accounts.reduce(into: [:]) { apis, account in
            apis[account.id] = tokenForAccount(account).map { makeAPI(account.apiBaseURL, $0) }
        }
    }

    /// Approve a pull request via its own account's client, optionally attaching a review
    /// message. On success we re-hydrate just this PR's gate so the Approve button disappears
    /// immediately (the viewer's review is strongly consistent). Merge, though, is gated on
    /// `mergeable_state`, which GitHub recomputes asynchronously — so if it isn't already unblocked
    /// we hand off to a background poll (`startMergeReadinessPoll`) that reveals Merge once the
    /// recompute lands, rather than blocking this call (and the inline composer) on it. An
    /// empty/whitespace-only message is sent as no body (plain approval). Returns whether GitHub took
    /// the approval; if not, `actionError` says why.
    @discardableResult
    func approve(_ item: AccountItem, message: String? = nil) async -> Bool {
        guard let api = actionAPI(for: item.account) else { return false }
        let issue = item.issue
        let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = (trimmed?.isEmpty ?? true) ? nil : trimmed
        do {
            try await api.approvePullRequest(repo: issue.repositorySlug, number: issue.number, body: body)
            let gate = await refreshPRState(for: item, using: api)
            if gate?.mergeable != true {
                startMergeReadinessPoll(for: item, using: api)
            }
            return true
        } catch {
            handleActionError(error, during: .approve, item: item)
            return false
        }
    }

    /// Merge a pull request with the chosen strategy via its own account's client. The merge is
    /// pinned to the head commit of the last hydration — the one the row's CI state describes — so
    /// a commit pushed since then is refused (409) instead of merged unseen. On success the PR is
    /// removed from every section (it's no longer open). Returns whether GitHub merged it; if not,
    /// `actionError` says why.
    @discardableResult
    func merge(_ item: AccountItem, method: MergeMethod) async -> Bool {
        guard let api = actionAPI(for: item.account) else { return false }
        let issue = item.issue
        let head = prHydrationMark[PRCheckKey(accountID: item.account.id, prID: issue.id)]?.head.sha
        do {
            try await api.mergePullRequest(repo: issue.repositorySlug, number: issue.number, method: method, sha: head)
            removeItem(id: item.id)
            return true
        } catch {
            handleActionError(error, during: .merge, item: item)
            return false
        }
    }

    /// Shared failure handling for quick actions. A 401 means the token is dead, so mirror the
    /// refresh behaviour — flag `sessionExpired` and prompt a reconnect — instead of a per-action
    /// failure; anything else says which PR it was and what stood in the way.
    private func handleActionError(_ error: Error, during action: AuthErrorCopy.QuickAction, item: AccountItem) {
        let ref = "\(item.issue.repositorySlug) #\(item.issue.number)"
        if case .http(401) = error as? GitHubClient.ClientError {
            markSessionExpired(accountID: item.account.id)
        } else {
            actionError = AuthErrorCopy.message(
                for: error, during: action, on: ref, apiBaseURL: item.account.apiBaseURL
            )
        }
        let verb = action.rawValue
        let reason = error.localizedDescription
        Log.network
            .error("\(verb, privacy: .public) failed for \(ref, privacy: .public): \(reason, privacy: .public)")
    }
}
