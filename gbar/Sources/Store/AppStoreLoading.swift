import Foundation

/// Off-main-actor loading helpers for `AppStore.refresh()`. Kept `nonisolated static` and
/// state-free (everything arrives as parameters) so they run inside `TaskGroup`s and stay
/// `Sendable`-clean.
extension AppStore {
    /// Load one account's sections + inbox off the main actor. Never throws — errors are
    /// captured into the returned value so the merge step can surface them coherently.
    ///
    /// Stops at the first failure that the remaining requests would only repeat (`endsLoad`): they
    /// run one after the other, so an unreachable host would hold up every account for minutes.
    /// What wasn't asked counts as failed, never as empty.
    nonisolated static func load(
        account: Account,
        api: GitHubAPI,
        queries: [SearchQuery.Section]
    ) async
    -> AccountLoad {
        var load = AccountLoad(account: account)
        for section in queries where section.isRunnable {
            do {
                load.sections[section.id] = try await api.searchIssues(section.query)
            } catch {
                logFailure("search", account: account, error: error)
                load.failures.classify(error, account: account, fallback: "Failed to load \(section.title).")
                if load.failures.endsLoad { return load }
            }
        }
        // Without a single saved query there is no search to go by, so the token gets the benefit of
        // the doubt.
        let isTokenAccepted = !load.sections.isEmpty || !queries.contains(where: \.isRunnable)
        await loadInbox(into: &load, using: api, isTokenAccepted: isTokenAccepted)
        if load.failures.endsLoad { return load }
        await loadStarred(into: &load, using: api)
        return load
    }

    /// `isTokenAccepted` says that this token gets answers elsewhere. Only then is a 403 about the
    /// inbox. An IP allow list or a suspended user gets one for everything.
    private nonisolated static func loadInbox(
        into load: inout AccountLoad,
        using api: GitHubAPI,
        isTokenAccepted: Bool
    ) async {
        let startedAt = Date()
        do {
            load.notifications = try await api.notifications()
            load.notificationsSucceeded = true
            load.notificationsFetchedAt = startedAt
        } catch {
            logFailure("notifications", account: load.account, error: error)
            if isTokenAccepted, case .http(403) = error as? GitHubClient.ClientError {
                // Not a failed refresh: this token can't read notifications and won't on the next
                // poll either. The Inbox tab says so; everything else about the account works.
                load.inboxForbidden = true
            } else {
                load.failures.classify(error, account: load.account, fallback: nil)
            }
        }
    }

    /// Starred is a decorative cross-tab signal — a failure here must never surface an error
    /// message (it's not a section the user asked for), only note auth/rate-limit and skip the set.
    private nonisolated static func loadStarred(into load: inout AccountLoad, using api: GitHubAPI) async {
        do {
            load.starred = try await api.starredRepos()
            load.starredSucceeded = true
        } catch {
            load.failures.noteDecorative(error)
            logFailure("starred", account: load.account, error: error)
        }
    }

    /// Accumulates the failure signals from one account's load — expired session, a friendly
    /// message, and a rate-limit reset — so the load helpers can fold each caught error in.
    struct LoadFailures {
        /// The token was rejected, or there is none.
        var sessionExpired = false
        /// The host didn't answer: offline, a dead VPN, a timeout.
        var isUnreachable = false
        var message: String?
        /// When access is expected back after a rate limit. The poll loop backs off to the latest
        /// such time across accounts. nil when nothing was rate-limited this poll.
        var rateLimitedUntil: Date?

        /// Whether every further request for the account would fail the same way. After repeated
        /// 401s GitHub also locks out the user's valid credentials for a while.
        var endsLoad: Bool {
            sessionExpired || isUnreachable
        }

        /// Fold one failure in: a 401 flags the expired session; a transport error the unreachable
        /// host; a rate limit records the reset; otherwise apply `fallback` (a `nil` fallback is
        /// the inbox case — don't clobber a more important section error already set this pass).
        mutating func classify(_ error: Error, account: Account, fallback: String?) {
            switch error as? GitHubClient.ClientError {
            case .http(401):
                sessionExpired = true
                message = AuthErrorCopy.sessionExpired
            case let .rateLimited(until):
                rateLimitedUntil = until ?? Date().addingTimeInterval(AppStore.defaultBackOff)
                if message == nil { message = AuthErrorCopy.rateLimitMessage(until: until) }
            case nil where error is URLError:
                isUnreachable = true
                message = AuthErrorCopy.unreachable(account.apiBaseURL)
            default:
                if let fallback {
                    message = fallback
                } else if message == nil {
                    message = "Failed to load notifications."
                }
            }
        }

        /// Fold a decorative failure (starred): track auth/rate-limit but never surface a message.
        mutating func noteDecorative(_ error: Error) {
            switch error as? GitHubClient.ClientError {
            case .http(401): sessionExpired = true
            case let .rateLimited(until):
                rateLimitedUntil = until ?? Date().addingTimeInterval(AppStore.defaultBackOff)
            default: break
            }
        }
    }

    private nonisolated static func logFailure(_ what: String, account: Account, error: Error) {
        let reason = error.localizedDescription
        Log.network.error("\(what, privacy: .public) [\(account.login, privacy: .public)]: \(reason, privacy: .public)")
    }

    /// Hydrate one PR: fetch its detail (once), then best-effort its check runs and reviews,
    /// and derive the action gate. Throws on a rate limit only: then half an answer would be worse
    /// than what's already known, and the caller has to stop asking. Any other failed detail fetch
    /// yields an empty `PRState` so the row stays optimistic (buttons show as they did before
    /// hydration).
    /// `mergeInfo` is the viewer's repo merge signals (push access + allowed strategies), or
    /// nil when not yet hydrated. Set `includeChecks: false` for a gate-only refresh (e.g. after
    /// an approval, where CI can't have changed) to skip the extra check-runs request.
    nonisolated static func fetchPRState(
        for item: SearchIssue,
        login: String,
        mergeInfo: RepoMergeInfo?,
        using api: GitHubAPI,
        includeChecks: Bool = true
    ) async throws
    -> PRState {
        let repo = item.repositorySlug
        let detail = try await GitHubClient.unlessLimited {
            try await api.pullRequest(repo: repo, number: item.number)
        }
        guard let detail else {
            Log.network.debug("pr detail skip #\(item.number, privacy: .public)")
            return PRState(checks: nil, gate: nil, head: nil)
        }
        let checks = includeChecks
            ? try await fetchChecks(
                repo: repo,
                ref: detail.head.sha,
                branch: detail.head.ref,
                number: item.number,
                using: api
            )
            : nil
        // `alreadyApproved` is irrelevant for the viewer's own PRs (Approve is hidden
        // synchronously in the row anyway), so skip the reviews call for them — it saves a
        // request per own-PR per poll, which matters against GitHub's hourly rate limit.
        let isOwnPR = item.user?.login.lowercased() == login.lowercased()
        let reviews: [PullRequestReview] = if isOwnPR {
            []
        } else {
            try await GitHubClient.unlessLimited {
                try await api.reviews(repo: repo, number: item.number)
            } ?? []
        }
        let gate = deriveGate(detail: detail, reviews: reviews, login: login, mergeInfo: mergeInfo)
        return PRState(checks: checks, gate: gate, head: detail.head, diff: detail.diffStat)
    }

    /// Re-fetch just a PR's check-runs against a known head sha, reusing an already-derived gate.
    /// Used when a poll finds the PR unchanged (`updated_at` didn't advance) so the detail+reviews
    /// refetch is skipped — but CI can still flip on the same commit (a re-run), so the check-runs
    /// are always re-read to keep the pass/fail banner honest. Throws on a rate limit only; any other
    /// failed checks fetch yields a `nil` checks (dot cleared, baseline preserved), matching
    /// `fetchPRState`.
    nonisolated static func fetchChecksState(
        repo: String,
        number: Int,
        head: PullRequestDetail.Head,
        cachedGate: PRGate,
        using api: GitHubAPI
    ) async throws
    -> PRState {
        let checks = try await fetchChecks(repo: repo, ref: head.sha, branch: head.ref, number: number, using: api)
        return PRState(checks: checks, gate: cachedGate, head: head)
    }

    /// Map a PR's check runs (at `ref`) to a `PRChecks`, or nil if it has no checks or the fetch
    /// fails for any reason but a rate limit. `branch` labels the check rows; `number` is only for
    /// the skip log line.
    private nonisolated static func fetchChecks(
        repo: String,
        ref: String,
        branch: String,
        number: Int,
        using api: GitHubAPI
    ) async throws
    -> PRChecks? {
        let list = try await GitHubClient.unlessLimited { try await api.checkRuns(repo: repo, ref: ref) }
        guard let list else {
            Log.network.debug("ci skip #\(number, privacy: .public)")
            return nil
        }
        return checksModel(from: list, repo: repo, branch: branch)
    }

    /// Roll a set of already-fetched check runs into a `PRChecks`, or nil when the PR has none.
    /// Pure — shared by the REST `fetchChecks` and the GraphQL batch path (`state(from:)`), so both
    /// derive the CI status and rows identically.
    nonisolated static func checksModel(from list: CheckRunList, repo: String, branch: String) -> PRChecks? {
        guard let status = list.ciRollup else { return nil }
        let models = list.runs.map { $0.checkRowModel(repo: repo, branch: branch) }
        return PRChecks(status: status, checks: models)
    }

    /// Build a `PRState` from a batched `PullRequestBundle` using the same `deriveGate`/`ciRollup`
    /// logic the REST path runs — so a GraphQL-hydrated PR is indistinguishable from a REST one
    /// downstream. `repo` labels the check rows; `login` spots the viewer's own approval — for the
    /// viewer's own PR reviews are ignored (Approve is hidden in the row anyway), matching
    /// `fetchPRState`, so `alreadyApproved` never reads a self-approval.
    nonisolated static func state(from bundle: PullRequestBundle, login: String, repo: String) -> PRState {
        let checkRuns = CheckRunList(runs: bundle.checkRuns, isTruncated: bundle.checksTruncated)
        let checks = checksModel(from: checkRuns, repo: repo, branch: bundle.detail.head.ref)
        let isOwnPR = bundle.detail.user?.login.lowercased() == login.lowercased()
        let reviews = isOwnPR ? [] : bundle.reviews
        let gate = deriveGate(detail: bundle.detail, reviews: reviews, login: login, mergeInfo: bundle.mergeInfo)
        return PRState(checks: checks, gate: gate, head: bundle.detail.head, diff: bundle.detail.diffStat)
    }

    /// Derive the action gate from PR detail + reviews. Pure so it's unit-testable.
    /// - `alreadyApproved`: the viewer's *latest* definitive review (approve / changes /
    ///   dismissed — comment & pending don't count) is an approval. Relies on GitHub returning
    ///   reviews oldest-first; the client paginates to the last page (capped) so the latest
    ///   verdict is included even on a heavily-reviewed PR.
    /// - `mergeable`: GitHub would show a live Merge button (open, non-draft, a clean-ish
    ///   `mergeable_state`) *and* the viewer has push access. Stays optimistic where the answer
    ///   is genuinely unknown — `nil`/`"unknown"` mergeable_state (GitHub still computing after a
    ///   push) or `nil` merge info — so a valid Merge button never flickers away; only the
    ///   definitively-bad states (blocked/dirty/behind/draft/closed) hide it.
    /// - `allowedMergeMethods`: the repo's enabled strategies, or all three until `mergeInfo`
    ///   hydrates (optimistic — the inline picker never shows fewer than reality).
    nonisolated static func deriveGate(
        detail: PullRequestDetail,
        reviews: [PullRequestReview],
        login: String,
        mergeInfo: RepoMergeInfo?
    )
    -> PRGate {
        let me = login.lowercased()
        let mine = reviews.filter { review in
            review.user?.login.lowercased() == me
                && ["APPROVED", "CHANGES_REQUESTED", "DISMISSED"].contains(review.state)
        }
        let alreadyApproved = mine.last?.state == "APPROVED"

        let mergeableStateOK: Bool = switch detail.mergeableState {
        case nil,
             "unknown": true // indeterminate → optimistic
        case let state?: ["clean", "unstable", "has_hooks"].contains(state)
        }
        let stateOK = detail.state == "open" && detail.draft != true && mergeableStateOK
        let mergeable = stateOK && (mergeInfo?.canMerge ?? true)

        return PRGate(
            alreadyApproved: alreadyApproved,
            mergeable: mergeable,
            allowedMergeMethods: mergeInfo?.allowedMethods ?? MergeMethod.allCases
        )
    }
}

extension PullRequestDetail {
    /// The changed lines, nil when GitHub left either number out.
    var diffStat: PRDiffStat? {
        guard let additions, let deletions else { return nil }
        return PRDiffStat(additions: additions, deletions: deletions)
    }
}
