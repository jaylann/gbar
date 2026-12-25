import Foundation

/// The per-repo feeds — GitHub Actions workflow runs and Releases — hydrated over the curated
/// `watchlist`. Split out of `AppStore` like `AppStoreHydration`; this wave owns `actionRuns`,
/// `releases`, and the `repoFeedsTask`/`repoFeedsGeneration` staleness pair, and mirrors the
/// best-effort, capped-concurrency, generation-guarded shape of `hydrateChecks`.
extension AppStore {
    // MARK: View-facing projections (account-filtered)

    /// Actions runs to show: the filtered account's own, or everyone's with each run once.
    var visibleActionRuns: [AccountActionRun] {
        Array(visibleRows(of: actionRuns, account: \.account, id: \.run.id).prefix(Self.actionRunsDisplayCap))
    }

    /// Releases to show: the filtered account's own, or everyone's with each release once.
    var visibleReleases: [AccountRelease] {
        Array(visibleRows(of: releases, account: \.account, id: \.release.id).prefix(Self.releasesDisplayCap))
    }

    /// Apply the account filter to a feed. Without one, a row that several accounts on the same host
    /// can see is listed once, as the first account's (in account order) that has it. That happens
    /// here and not in the stored feed, so filtering by another account still finds its own row.
    private func visibleRows<Row>(
        of feed: [Row],
        account: (Row) -> Account,
        id: (Row) -> Int
    )
    -> [Row] {
        if let filter = accountFilter { return feed.filter { account($0).id == filter } }
        guard accounts.count > 1 else { return feed }
        var seen = Set<HostScopedID>()
        var shown = IndexSet()
        for owner in accounts {
            let host = Self.webHost(of: owner)
            for (index, row) in feed.enumerated() where account(row).id == owner.id {
                if seen.insert(HostScopedID(host: host, id: id(row))).inserted { shown.insert(index) }
            }
        }
        return shown.map { feed[$0] }
    }

    /// Run and release ids are only unique on their own host.
    private struct HostScopedID: Hashable {
        let host: URL
        let id: Int
    }

    /// Two accounts are on the same host when their web hosts match, however their API URLs are
    /// spelled.
    private static func webHost(of account: Account) -> URL {
        AppConfig.webBaseURL(forAPI: account.apiBaseURL)
    }

    /// The Actions tab badge: runs that need attention — failing or still running (filtered).
    /// The tab stays quiet (`nil`) when everything's green, matching the actionable-count spirit
    /// of the PR badge rather than showing a raw run total.
    var actionRunsAttentionCount: Int {
        visibleActionRuns.count { $0.run.ciStatus == .failure || $0.run.ciStatus == .pending }
    }

    /// Whether a watched repo's account has also starred it (case-insensitive) — lets the
    /// "Starred" chip narrow the Actions/Releases tabs the same way it narrows the others.
    func isStarred(_ item: AccountActionRun) -> Bool {
        isStarred(repo: item.repo, by: item.account)
    }

    func isStarred(_ item: AccountRelease) -> Bool {
        isStarred(repo: item.repo, by: item.account)
    }

    /// Without an account filter one row stands for every account on its host that can see it, so a
    /// star from any of them counts.
    private func isStarred(repo: String, by account: Account) -> Bool {
        func hasStarred(_ account: Account) -> Bool {
            starredByAccount[account.id]?.contains(repo.lowercased()) ?? false
        }
        guard accountFilter == nil else { return hasStarred(account) }
        let host = Self.webHost(of: account)
        return accounts.contains { hasStarred($0) && Self.webHost(of: $0) == host }
    }

    // MARK: Watchlist mutators

    /// Validate + append an `owner/name` entry. Returns false (and leaves the list untouched)
    /// for malformed input or a case-insensitive duplicate, so the pane can show inline feedback.
    @discardableResult
    func addWatchRepo(_ raw: String) -> Bool {
        guard let slug = Self.normalizedSlug(raw) else { return false }
        guard !watchlist.contains(where: { $0.caseInsensitiveCompare(slug) == .orderedSame }) else { return false }
        watchlist.append(slug)
        // Whoever puts a repo back in wants it looked for again.
        repoRefusals = repoRefusals.filter { $0.key.repo != slug.lowercased() }
        return true
    }

    func deleteWatchRepo(at offsets: IndexSet) {
        watchlist.remove(atOffsets: offsets)
    }

    func moveWatchRepo(from source: IndexSet, to destination: Int) {
        watchlist.move(fromOffsets: source, toOffset: destination)
    }

    // MARK: Starred merge

    /// Fold each account's starred slugs into `starredByAccount` (lowercased). A failed fetch
    /// (`starredSucceeded == false`) leaves the account's prior set untouched, so a transient
    /// error can't drop the star marks / Starred filter for a poll.
    func mergeStarred(_ loads: [Account.ID: AccountLoad]) {
        for account in accounts {
            guard let load = loads[account.id], load.starredSucceeded else { continue }
            starredByAccount[account.id] = Set(load.starred.map { $0.lowercased() })
        }
    }

    // MARK: Repo-feed hydration

    /// One watched repo resolved to the account (and its client) that will fetch it.
    struct RepoRef {
        let account: Account
        let slug: String
        let api: GitHubAPI

        var key: RepoKey {
            RepoKey(account, repo: slug)
        }
    }

    /// One repo as one account sees it. The host is part of it, because an account id is only a login.
    struct RepoKey: Hashable {
        let accountID: Account.ID
        let host: URL
        /// The slug in lower case.
        let repo: String

        init(_ account: Account, repo: String) {
            accountID = account.id
            host = account.apiBaseURL
            self.repo = repo.lowercased()
        }
    }

    /// GitHub refused an account both feeds of a repo. With several accounts that is the normal case
    /// for every private repo, and it cost two requests per account and repo on each poll. So it is
    /// remembered, until `askAgainAt` or until the user wants to know: with the refresh button, or by
    /// adding the repo again.
    struct RepoRefusal {
        /// Whether it was a 404 on both. A 403 says that the repo is there.
        let isNotFound: Bool
        let askAgainAt: Date
    }

    nonisolated static let repoRefusalLifetime: TimeInterval = 60 * 60

    /// How many watched repos are followed — a ceiling on the request fan-out so a long watchlist
    /// can't blow the rate limit. It counts repos: every account asks for each of them on its own
    /// budget, with two requests (runs + releases). Settings marks the repos beyond it.
    static let reposScanCap = 24
    /// How many rows each tab shows — they are a recency digest, not an archive. The stored feeds
    /// hold every account's rows and are bounded by the scan cap.
    static let actionRunsDisplayCap = 100
    static let releasesDisplayCap = 50

    /// The watched repos that are followed: valid, each once, and as many as the cap allows.
    /// Blank/malformed slugs (not exactly `owner/name`) are skipped.
    var followedRepos: [String] {
        var seen = Set<String>()
        let slugs = watchlist.compactMap(Self.normalizedSlug).filter { seen.insert($0.lowercased()).inserted }
        return Array(slugs.prefix(Self.reposScanCap))
    }

    /// Why a watched repo contributes nothing to the CI and Releases tabs.
    enum WatchRepoIssue {
        /// It comes after the first `reposScanCap` repos.
        case overCap
        /// GitHub doesn't know it, or hides it from every connected account.
        case notFound
    }

    /// What's wrong with a watchlist entry, if anything. A repo counts as not found only while
    /// nobody is left who might still see it: every account was asked and none is expired.
    /// (Malformed entries are the pane's to flag; they never become a request.)
    func watchRepoIssue(_ entry: String) -> WatchRepoIssue? {
        guard let slug = Self.normalizedSlug(entry)?.lowercased() else { return nil }
        guard followedRepos.contains(where: { $0.lowercased() == slug }) else { return .overCap }
        return !sessionExpired && missingWatchRepos.contains(slug) ? .notFound : nil
    }

    /// Resolve the watchlist into concrete fetch targets: each followed repo paired with **every**
    /// signed-in account's client, since a watched repo might only be visible to one of them (misses
    /// 404 and drop out best-effort).
    func watchedRepoRefs(apis: [Account.ID: GitHubAPI]) -> [RepoRef] {
        followedRepos.flatMap { slug in
            accounts.compactMap { account in
                apis[account.id].map { RepoRef(account: account, slug: slug, api: $0) }
            }
        }
    }

    /// Trim a watchlist entry and validate it as an `owner/name` slug, returning nil for blank or
    /// malformed input (empty parts, missing or extra `/`). Keeps the original case — GitHub repo
    /// paths are case-insensitive on fetch, and the display should reflect what the user typed.
    static func normalizedSlug(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        // Constrain each component to GitHub's owner/repo charset. This rejects interior
        // whitespace (a typo, not a repo path) and — importantly — `.`/`..` traversal segments, so
        // a slug can never rewrite the request path (e.g. `../foo`) when interpolated into a URL.
        guard parts.allSatisfy(Self.isValidSlugComponent) else { return nil }
        return trimmed
    }

    private static let slugComponentChars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"
    )

    private static func isValidSlugComponent(_ part: Substring) -> Bool {
        part != "." && part != ".." && part.unicodeScalars.allSatisfy(slugComponentChars.contains)
    }

    /// What one `RepoRef` came back with. A nil feed failed; an empty one is an answer.
    struct RepoFeedLoad {
        let ref: RepoRef
        let runs: [AccountActionRun]?
        let releases: [AccountRelease]?
        /// Set if both endpoints refused, as opposed to a repo without runs or releases.
        let refusal: RepoRefusal?
    }

    /// Best-effort Actions + Releases hydration across the watched repos. Supersedes any prior
    /// wave, then fetches each repo's recent runs and releases with capped concurrency, folding
    /// the results into `actionRuns`/`releases` (sorted newest-first). Stale runs
    /// (a superseded `generation`) drop their writes. `apis` leaves out the accounts that can't be
    /// asked right now; they keep their rows. An account isn't asked for a repo it was just refused.
    func hydrateRepoFeeds(apis: [Account.ID: GitHubAPI]) {
        repoFeedsTask?.cancel()
        repoFeedsGeneration += 1
        let now = Date()
        let refs = watchedRepoRefs(apis: apis).filter { repoRefusals[$0.key].map { $0.askAgainAt <= now } ?? true }
        guard !refs.isEmpty else {
            // Nothing watched (or nobody to ask): publish what that leaves and mark loaded so the
            // tabs show the "add repos" nudge rather than a perpetual skeleton.
            publishRepoFeeds([], apis: apis)
            repoFeedsTask = nil
            return
        }
        repoFeedsTask = repoFeedsWave(refs: refs, apis: apis, generation: repoFeedsGeneration)
    }

    private func repoFeedsWave(
        refs: [RepoRef],
        apis: [Account.ID: GitHubAPI],
        generation: Int
    )
    -> Task<Void, Never> {
        Task { [weak self] in
            let loads = await withTaskGroup(of: RepoFeedLoad.self) { group -> [RepoFeedLoad] in
                var next = 0
                func schedule() {
                    guard next < refs.count else { return }
                    let ref = refs[next]
                    next += 1
                    group.addTask { await Self.fetchRepoFeed(ref) }
                }
                for _ in 0..<Self.checksConcurrency {
                    schedule()
                }
                var loads: [RepoFeedLoad] = []
                while let load = await group.next() {
                    loads.append(load)
                    schedule()
                }
                return loads
            }
            guard let self, self.repoFeedsGeneration == generation, !Task.isCancelled else { return }
            self.publishRepoFeeds(loads, apis: apis)
            self.repoFeedsTask = nil
        }
    }

    /// Fold one wave's answers into the two feeds. A feed that failed, or whose account wasn't asked
    /// (missing from `apis`), keeps its previous rows — unless the repo is no longer watched or the
    /// account no longer connected.
    private func publishRepoFeeds(_ loads: [RepoFeedLoad], apis: [Account.ID: GitHubAPI]) {
        let watched = Set(watchlist.compactMap { Self.normalizedSlug($0)?.lowercased() })
        func isUnanswered(_ account: Account, repo: String, failed: Set<RepoKey>) -> Bool {
            accounts.contains(where: account.isSameIdentity)
                && watched.contains(repo.lowercased())
                && (apis[account.id] == nil || failed.contains(RepoKey(account, repo: repo)))
        }
        let failedRuns = Set(loads.filter { $0.runs == nil }.map(\.ref.key))
        let keptRuns = actionRuns.filter { isUnanswered($0.account, repo: $0.repo, failed: failedRuns) }
        actionRuns = (loads.flatMap { $0.runs ?? [] } + keptRuns)
            .sorted { $0.run.updatedAt > $1.run.updatedAt }
        let failedReleases = Set(loads.filter { $0.releases == nil }.map(\.ref.key))
        let keptReleases = releases.filter { isUnanswered($0.account, repo: $0.repo, failed: failedReleases) }
        releases = (loads.flatMap { $0.releases ?? [] } + keptReleases)
            .sorted { $0.release.sortDate > $1.release.sortDate }
        for load in loads {
            repoRefusals[load.ref.key] = load.refusal
        }
        missingWatchRepos = missingRepos(apis: apis)
        hasLoadedRepoFeeds = true
    }

    /// The followed repos every account got a 404 for, in this wave or in one before that still
    /// counts. None while an account is left out of the wave (it is expired or unreachable), since
    /// that may be the one that can see them.
    private func missingRepos(apis: [Account.ID: GitHubAPI]) -> Set<String> {
        guard accounts.allSatisfy({ apis[$0.id] != nil }) else { return [] }
        return Set(followedRepos.map { $0.lowercased() }.filter { repo in
            accounts.allSatisfy { repoRefusals[RepoKey($0, repo: repo)]?.isNotFound == true }
        })
    }

    /// Fetch one repo's runs and releases concurrently, tagging each with its account + slug.
    /// Best-effort: never throws, a failed endpoint is a nil feed.
    private nonisolated static func fetchRepoFeed(_ ref: RepoRef) async -> RepoFeedLoad {
        async let runsAnswer = answer { try await ref.api.workflowRuns(repo: ref.slug) }
        async let releasesAnswer = answer { try await ref.api.releases(repo: ref.slug) }
        let (runs, releases) = await (runsAnswer, releasesAnswer)
        var refusal: RepoRefusal?
        if let runsRefusal = runs.refusal, let releasesRefusal = releases.refusal {
            refusal = RepoRefusal(
                isNotFound: runsRefusal == 404 && releasesRefusal == 404,
                askAgainAt: Date().addingTimeInterval(repoRefusalLifetime)
            )
        }
        return RepoFeedLoad(
            ref: ref,
            runs: runs.rows?.map { AccountActionRun(account: ref.account, repo: ref.slug, run: $0) },
            // Drafts have no publish date and read as noise in a "what shipped" digest — drop them.
            releases: releases.rows?
                .filter { !$0.draft }
                .map { AccountRelease(account: ref.account, repo: ref.slug, release: $0) },
            refusal: refusal
        )
    }

    /// The rows a feed request returned, or nil when it failed. A refusal (404, 403) is an answer:
    /// every account asks for every watched repo, and one that can't see it just has no rows. Then
    /// `refusal` is the status.
    private nonisolated static func answer<Row: Sendable>(
        _ request: () async throws -> [Row]
    ) async
    -> (rows: [Row]?, refusal: Int?) {
        do {
            return try await (request(), nil)
        } catch let GitHubClient.ClientError.http(status) where status == 404 || status == 403 {
            return ([], status)
        } catch {
            return (nil, nil)
        }
    }
}

extension Release {
    /// The date the digest sorts on: published time, falling back to creation for the rare
    /// undated release that slips through the draft filter.
    var sortDate: Date {
        publishedAt ?? createdAt
    }
}

#if DEBUG
extension AppStore {
    /// Test hook: await the current repo-feeds wave (if any) to completion.
    func awaitRepoFeedsHydration() async {
        await repoFeedsTask?.value
    }
}
#endif
