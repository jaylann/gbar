import Foundation

/// Fetch planning, repository-permission resolution, and the CI/gate hydration wave itself.
/// Split out of `AppStore` to keep that file focused; these helpers own hydration-internal
/// state (`repoMergeInfo`, `prChecks`, `prGates`, `prDiffStats`, `checksTask`/`checksGeneration`).
extension AppStore {
    /// Backoff schedule for the background post-approve merge-readiness poll. GitHub recomputes a
    /// PR's `mergeable_state` asynchronously after an approval re-evaluates branch protection, so
    /// the first refetch still reads the stale `"blocked"` and Merge would stay hidden. We refetch
    /// on these delays until the gate reports mergeable (or the schedule is exhausted) — capped
    /// backoff, ~18s total. It runs off the approve call's path (see `startMergeReadinessPoll`), so
    /// a generous window costs the user nothing: the composer has already closed.
    static let approveRefreshRetryDelays: [Duration] = [
        .milliseconds(800), .milliseconds(1200), .milliseconds(1800), .milliseconds(2500),
        .seconds(3), .seconds(4), .seconds(5),
    ]

    /// One PR to hydrate: its key, the issue, the owning account's `login` (to spot the
    /// viewer's own approvals) and that account's API client.
    struct PRFetch {
        let key: PRCheckKey
        let issue: SearchIssue
        let login: String
        let api: GitHubAPI
        /// No list this poll loaded has the PR (see `AccountItem.isCarriedOver`). Its CI state is
        /// kept up to date, but a result is announced only once GitHub lists the PR again.
        let isCarriedOver: Bool
    }

    /// A PR's state at its last successful hydration, so the next wave can cheaply refresh it.
    struct HydrationMark {
        /// The search `updated_at` we hydrated against. GitHub bumps it on a push/comment/label/
        /// review, so an equal value means the gate we derived (and the reviews behind it) are
        /// still current — the detail+reviews refetch can be skipped. `.distantPast`, which no PR
        /// has, when that can't be said and only the head is known.
        let updatedAt: Date
        /// The head (sha + ref) we hydrated. Lets an unchanged poll re-read check-runs against the
        /// same commit without re-fetching the detail (CI can still flip on a re-run). A merge is
        /// pinned to it, so it has to be there for as long as the gate that offers Merge is.
        let head: PullRequestDetail.Head
    }

    /// The reusable mark for a PR whose gate is still current — we hold a hydrated gate and the
    /// PR's `updated_at` hasn't advanced since that hydration. When present, the wave skips this
    /// PR's detail+reviews refetch and only re-reads its check-runs (see `fetchChecksState`),
    /// turning a 3-request hydration into 1. `nil` (→ full refetch) when never hydrated, no cached
    /// gate, or `updated_at` is missing/changed.
    func reusableMark(for pr: PRFetch) -> HydrationMark? {
        guard let mark = prHydrationMark[pr.key],
              let gate = prGates[pr.key],
              // A shown Merge button must stay truthful: a base-branch advance can flip a PR's
              // `mergeable_state` to behind/dirty *without* bumping its `updated_at`, and a stale
              // "mergeable" gate would 405 on click. So never skip a mergeable PR — re-read its
              // detail (a cheap 304 while genuinely unchanged) to catch that.
              !gate.mergeable,
              let updated = pr.issue.updatedAt,
              mark.updatedAt == updated
        else { return nil }
        return mark
    }

    /// Distinct `(account, PR)` fetches — the same PR can appear in several sections, and each
    /// account has its own client. If one of them has it fresh and another carried over, the fresh
    /// row counts: its `updated_at` is the current one.
    func distinctPRFetches(from sections: [LoadedSection], apis: [Account.ID: GitHubAPI]) -> [PRFetch] {
        var seen = Set<PRCheckKey>()
        let items = sections.flatMap(\.items).filter(\.issue.isPullRequest)
        return (items.filter { !$0.isCarriedOver } + items.filter(\.isCarriedOver)).compactMap { item in
            let key = PRCheckKey(accountID: item.account.id, prID: item.issue.id)
            guard seen.insert(key).inserted, let api = apis[item.account.id] else { return nil }
            return PRFetch(
                key: key,
                issue: item.issue,
                login: item.account.login,
                api: api,
                isCarriedOver: item.isCarriedOver
            )
        }
    }

    /// Cache key for `repoMergeInfo` — the viewer's merge signals are per account **and** repo.
    func repoPermissionKey(accountID: Account.ID, slug: String) -> String {
        "\(accountID)\n\(slug)"
    }

    /// Re-hydrate a single PR's action gate after a mutation such as an approval, so the
    /// Approve/Merge buttons reflect the new state immediately instead of waiting for the next
    /// poll. Reuses `fetchPRState`/`deriveGate` and the cached repo merge info, but only the gate:
    /// CI can't have changed on an approval, so we skip the check-runs request and leave
    /// `prChecks` untouched (a re-write would blink the CI dot on a flaky fetch). A failed detail
    /// fetch yields a `nil` gate, which we skip rather than blank a good one, and return the gate
    /// still in place. Guarded by `checksGeneration`: if a full hydration wave supersedes (and
    /// possibly prunes) this key while we fetch, we drop the write and let that wave own the state.
    /// Returns the resulting gate so the caller can decide whether to keep polling.
    @discardableResult
    func refreshPRState(for item: AccountItem, using api: GitHubAPI) async -> PRGate? {
        let key = PRCheckKey(accountID: item.account.id, prID: item.issue.id)
        let generation = checksGeneration
        // Stamp the moment we *issue* the fetch, not when we commit it: a later-issued fetch read a
        // newer server state, so it must win by recency even if an earlier-issued write commits after
        // it. See `gateWriteClock`/`publishChecks` (#84).
        let issueSeq = nextGateWriteSeq()
        let cacheKey = repoPermissionKey(accountID: item.account.id, slug: item.issue.repositorySlug)
        let mergeInfo = repoMergeInfo[cacheKey]
        let state = try? await Self.fetchPRState(
            for: item.issue, login: item.account.login, mergeInfo: mergeInfo, using: api, includeChecks: false
        )
        guard checksGeneration == generation else { return prGates[key] }
        guard let gate = state?.gate else { return prGates[key] } // failed fetch — keep the old gate
        // Defer to a concurrently-issued *newer* write (a wave fetch issued after us) rather than
        // clobber it with our older observation.
        guard issueSeq > (prGateSeq[key] ?? .min) else { return prGates[key] }
        prGates[key] = gate
        prGateSeq[key] = issueSeq
        // Merge is pinned to the commit of the last hydration. If there was none, this gate is what
        // offers it, so the pin is the commit it was read from.
        if prHydrationMark[key] == nil, let head = state?.head {
            prHydrationMark[key] = HydrationMark(updatedAt: .distantPast, head: head)
        }
        return gate
    }

    /// Advance and return the next `prGates` write-clock tick.
    func nextGateWriteSeq() -> Int {
        gateWriteClock += 1
        return gateWriteClock
    }

    /// After an approval that didn't immediately unblock Merge, poll the PR's gate in the
    /// background until it reports mergeable (or the backoff schedule is exhausted — the PR is
    /// genuinely still blocked, e.g. by a second required approval or a failing check). GitHub
    /// recomputes `mergeable_state` asynchronously after the approval, so a single refetch reads the
    /// stale `"blocked"`; this converges the Merge button to the truth without re-running the
    /// section search (which would drop the just-approved PR out of a `review-requested:@me`
    /// section before the viewer can merge it in place). Runs as a tracked, cancellable task so it
    /// never blocks the inline approve composer; superseded by the next approval and cancelled on
    /// sign-out.
    func startMergeReadinessPoll(for item: AccountItem, using api: GitHubAPI) {
        mergeReadinessTask?.cancel()
        mergeReadinessTask = Task { [weak self] in
            // Drop our own reference on normal completion so a finished poll doesn't linger
            // (matching `checksTask`/`repoFeedsTask`). If we were cancelled, a newer poll already
            // owns `mergeReadinessTask`, so leave it be.
            defer { if !Task.isCancelled { self?.mergeReadinessTask = nil } }
            for delay in Self.approveRefreshRetryDelays {
                await self?.sleep(delay)
                guard let self, !Task.isCancelled, self.isSignedIn else { return }
                // Stop once the PR has left every section (a full refresh dropped it) — there's no
                // row left to reveal Merge on, and writing its gate would only re-add stale cruft.
                guard self.prSections.contains(where: { $0.items.contains { $0.id == item.id } }) else { return }
                let gate = await self.refreshPRState(for: item, using: api)
                if gate?.mergeable == true { return }
            }
        }
    }

    /// Fetch the merge signals (push access + allowed strategies) for any `(account, repo)` in
    /// `prs` not already cached, and fold the results into `repoMergeInfo`. Best-effort: a failed
    /// fetch leaves the key absent, so the gate treats that repo's permission as unknown
    /// (optimistic). Guards `generation` so a superseded wave can't write stale info. Returns the
    /// accounts that ran into a rate limit: there is nothing more to ask for them in this wave.
    private func hydrateRepoPermissions(prs: [PRFetch], generation: Int) async -> Set<Account.ID> {
        var seen = Set<String>()
        let jobs = prs.compactMap { pr -> AccountJob<(key: String, info: RepoMergeInfo?)>? in
            let slug = pr.issue.repositorySlug
            let cacheKey = repoPermissionKey(accountID: pr.key.accountID, slug: slug)
            guard repoMergeInfo[cacheKey] == nil, seen.insert(cacheKey).inserted else { return nil }
            return AccountJob(accountID: pr.key.accountID) {
                let info = try await GitHubClient.unlessLimited { try await pr.api.repository(repo: slug) }
                guard let info else { return (cacheKey, nil) }
                let perms = info.permissions
                let canMerge = (perms?.push ?? false) || (perms?.maintain ?? false) || (perms?.admin ?? false)
                return (cacheKey, RepoMergeInfo(canMerge: canMerge, allowedMethods: info.allowedMergeMethods))
            }
        }
        var fetched: [String: RepoMergeInfo] = [:]
        let limited = await run(jobs, generation: generation) { fetched[$0.key] = $0.info }
        guard checksGeneration == generation else { return limited }
        repoMergeInfo.merge(fetched) { _, new in new }
        return limited
    }

    /// Snapshot the resolved merge info for each PR from `repoMergeInfo` (main-actor state) into
    /// a per-key map the off-actor fetch tasks can read without a hop.
    func mergePermissions(for prs: [PRFetch]) -> [PRCheckKey: RepoMergeInfo] {
        var result: [PRCheckKey: RepoMergeInfo] = [:]
        for pr in prs {
            let cacheKey = repoPermissionKey(accountID: pr.key.accountID, slug: pr.issue.repositorySlug)
            result[pr.key] = repoMergeInfo[cacheKey]
        }
        return result
    }

    /// Best-effort CI hydration across accounts: for every distinct PR (keyed per account),
    /// fetch its detail then its check runs using that account's client, roll them up, and
    /// stash the result in `prChecks`. Runs in a detached, non-blocking task with a capped
    /// `TaskGroup`; failures are swallowed. Stale runs are dropped via `checksGeneration`.
    func hydrateChecks(for sections: [LoadedSection], apis: [Account.ID: GitHubAPI]) {
        // Supersede any previous wave so it stops firing requests and can't clobber this one.
        checksTask?.cancel()
        checksGeneration += 1
        let prs = distinctPRFetches(from: sections, apis: apis)
        // Prune entries for PRs no longer in the list so a dropped-out PR's stale CI dot can't
        // linger (and `prChecks` can't grow unbounded). Prune the notification baseline the same
        // way so a PR that leaves every section doesn't retain a stale entry in it (bug #5).
        // A PR still in the list keeps its key even when its fetch fails or its account can't be
        // asked right now, so its baseline survives — that's what protects bug #3. The mark is
        // pruned alongside so an unchanged PR that stays in the list keeps its reuse hint.
        pruneHydrationMaps(keepingLive: Self.prKeys(in: sections))
        guard !prs.isEmpty else {
            checksTask = nil
            return
        }
        checksTask = checksWave(prs: prs, generation: checksGeneration)
    }

    /// Every PR in `sections`, rows carried over from an earlier poll included.
    private static func prKeys(in sections: [LoadedSection]) -> Set<PRCheckKey> {
        Set(sections.flatMap(\.items).filter(\.issue.isPullRequest).map {
            PRCheckKey(accountID: $0.account.id, prID: $0.issue.id)
        })
    }

    /// Prune the per-PR hydration + CI-baseline maps down to `live` — the PR keys still present in
    /// the sections. Shared by the hydration wave (which prunes before fetching) and the
    /// rate-limited skip path (`kickOffHydration`, which prunes without fetching), so a PR that
    /// left every section can't keep a stale CI dot, gate, diff stat, or `checkBaselines` entry in
    /// either case. A PR still in the list whose fetch later fails keeps its key (it's in `live`), so
    /// its baseline survives — the invariant behind bug #3.
    func pruneHydrationMaps(keepingLive live: Set<PRCheckKey>) {
        prChecks = prChecks.filter { live.contains($0.key) }
        prGates = prGates.filter { live.contains($0.key) }
        prGateSeq = prGateSeq.filter { live.contains($0.key) }
        prHydrationMark = prHydrationMark.filter { live.contains($0.key) }
        prDiffStats = prDiffStats.filter { live.contains($0.key) }
        checkBaselines = checkBaselines.filter { live.contains($0.key) }
    }

    /// When rate-limited, do the lightweight bookkeeping the skipped N+1 waves still owe and report
    /// that hydration should be skipped: prune the CI/gate maps to the live PR set (normally
    /// hydrateChecks' job) so a PR that dropped out of every section can't keep a stale dot/gate,
    /// and mark the repo feeds loaded so the Actions/Releases tabs show their empty/nudge state —
    /// not a perpetual skeleton — even when the *first* poll is the one that's rate-limited.
    /// Returns `false` (hydrate normally) when not rate-limited.
    func hydrationSkippedForRateLimit() -> Bool {
        guard isRateLimited else { return false }
        // Supersede any wave still in flight from the previous poll: its `pending` snapshot predates
        // this prune, so letting it publish would re-add the exact stale keys pruned below (and it
        // would keep burning the rate-limited budget).
        checksTask?.cancel()
        checksGeneration += 1
        pruneHydrationMaps(keepingLive: Self.prKeys(in: sections))
        hasLoadedRepoFeeds = true
        return true
    }

    /// The capped-concurrency hydration wave. Stale runs (a superseded `generation`) drop their
    /// writes.
    private func checksWave(prs: [PRFetch], generation: Int) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            // GraphQL fast path: one batched query per account (detail + reviews + checks + repo
            // merge signals), collapsing the per-PR REST N+1. Any account/PR the batch can't cover
            // drops to the REST path below.
            var restPRs = prs
            if useGraphQLBatch {
                restPRs = await drainBatched(prs: prs, generation: generation)
            }
            // REST fallback (and the whole path when GraphQL is disabled): resolve per-repo merge
            // info first so each PR's gate knows it up front, then run the per-PR fetch wave.
            let limited = await hydrateRepoPermissions(prs: restPRs, generation: generation)
            restPRs.removeAll { limited.contains($0.key.accountID) }
            guard !restPRs.isEmpty, checksGeneration == generation else { return }
            await drainChecks(prs: restPRs, generation: generation)
        }
    }

    /// GraphQL fast path: issue one `pullRequestBatch` per account, map each returned bundle through
    /// the same `deriveGate`/`ciRollup` logic the REST path uses, and fold the results via the shared
    /// publish path. Returns the PRs that still need REST hydration — those on an account whose batch
    /// threw (a GHE server missing a field, a transport error) or a PR the batch couldn't resolve
    /// (no access). Not among them are the PRs of an account that has to wait (see `fetchBatch`),
    /// which keep the CI state they had. Each bundle's repo merge info is folded into `repoMergeInfo`
    /// so a later gate-only `refreshPRState` after an approval still finds it. Stale runs (a
    /// superseded generation) bail.
    private func drainBatched(prs: [PRFetch], generation: Int) async -> [PRFetch] {
        var fallback: [PRFetch] = []
        var pending = pendingHydration()
        for (accountID, accountPRs) in Dictionary(grouping: prs, by: { $0.key.accountID }) {
            // Issue-time write-clock tick per PR — assigned *before* the batch fetch (each bundle
            // carries a full gate), so a batch that observed an older gate loses to a merge-poll
            // write issued after it, matching the REST drain's per-fetch stamping (#84). Ticked on
            // the actor here since the fetch below is the only suspension point.
            let issueSeq = accountPRs.reduce(into: [PRCheckKey: Int]()) { $0[$1.key] = nextGateWriteSeq() }
            let batch = await fetchBatch(accountPRs, accountID: accountID, generation: generation)
            // Superseded while fetching this account's batch → drop without folding (no banners, no
            // baseline advance) and without fallback; the newer wave owns the state.
            guard checksGeneration == generation else { return [] }
            guard let bundles = batch else { continue }
            var didFold = false
            for pr in accountPRs {
                let ref = PRRef(repo: pr.issue.repositorySlug, number: pr.issue.number)
                guard let bundle = bundles[ref] else {
                    fallback.append(pr) // no access, or no usable batch at all → try REST for this one
                    continue
                }
                if let mergeInfo = bundle.mergeInfo {
                    repoMergeInfo[repoPermissionKey(accountID: pr.key.accountID, slug: pr.issue.repositorySlug)]
                        = mergeInfo
                }
                let state = Self.state(from: bundle, login: pr.login, repo: pr.issue.repositorySlug)
                let freshSeq = state.gate != nil ? issueSeq[pr.key] : nil
                fold(state, of: pr, gateIssueSeq: freshSeq, into: &pending)
                didFold = true
            }
            // Publish each account's folds right away — under the same generation those folds (and
            // their CI banners / baseline advances, fired inside `fold`) committed under.
            // There's no suspension between the guard above and here, so this is atomic per account:
            // a *later* account's batch getting superseded then can't strand this account's already-
            // fired banners with no matching `publishChecks`.
            if didFold { publishChecks(pending, generation: generation) }
        }
        return fallback
    }

    /// One account's batch, with a PR missing from it if REST has to be asked instead: all of them
    /// when the batch as a whole failed. nil when the account has to wait and REST is no way out.
    /// - GraphQL has a budget of its own. While that is spent the account's CI loading pauses, and
    ///   nothing else does. REST would take up to three requests per PR from the other budget.
    /// - Any other limit counts for everything (see `recordRateLimit`).
    private func fetchBatch(
        _ prs: [PRFetch],
        accountID: Account.ID,
        generation: Int
    ) async
    -> [PRRef: PullRequestBundle]? {
        guard let api = prs.first?.api, graphQLPausedUntil[accountID].map({ $0 <= Date() }) ?? true else { return nil }
        do {
            return try await api.pullRequestBatch(prs.map {
                PRRef(repo: $0.issue.repositorySlug, number: $0.issue.number)
            })
        } catch let spent as GitHubGraphQL.BudgetSpent {
            guard checksGeneration == generation else { return nil }
            let end = spent.until ?? Date().addingTimeInterval(Self.defaultBackOff)
            graphQLPausedUntil[accountID] = end
            Log.network.info("graphql budget spent, ci pauses until \(end, privacy: .public)")
            return nil
        } catch let GitHubClient.ClientError.rateLimited(until) {
            if checksGeneration == generation { recordRateLimit(until: until) }
            return nil
        } catch {
            return [:]
        }
    }

    /// Run the capped-concurrency detail+check-runs fetch for `prs`, folding each result into
    /// working copies of the hydration maps and publishing them in batches. The fetches run
    /// off-actor; the folds and whole-map publishes happen here on the main actor.
    ///
    /// Publishing in batches is deliberate: every write to `prChecks`/`prGates` invalidates every
    /// view that reads them, so writing 50 PRs one at a time triggers 50 render passes during the
    /// post-open wave — the dominant menu jank. Reassigning the whole map once per batch collapses
    /// each batch into a single invalidation while still revealing CI state progressively.
    ///
    /// An account that runs into a rate limit on the way is left at that (see `run`); its PRs keep
    /// the CI state they had.
    private func drainChecks(prs: [PRFetch], generation: Int) async {
        // Decide each PR's plan on the actor (reading `prGates`/`prHydrationMark`), so the jobs
        // below just run what is already decided.
        let plans = fetchPlans(for: prs, mergeInfoByKey: mergePermissions(for: prs))
        // Issue-time write-clock tick per full fetch (a checks-only plan carries the cached gate
        // unchanged, so it never competes). Ticked *before* the fetches run, not when they fold: a
        // full fetch folds only after its slow checks/reviews legs, so a fetch that observed an older
        // gate can commit after a fresher poll write. Comparing issue ticks lets the observation that
        // read newer state win regardless of commit order (#84). Granularity is the whole wave vs. a
        // concurrent poll — the poll either issued before this drain (lower tick) or after (higher) —
        // which is the level the poll-vs-wave decision turns on. (Assigned here because the jobs run
        // off the actor and can't tick its clock.)
        // Note: because the whole wave shares one issue instant, a poll that issues mid-drain beats
        // even a late-queued key whose own network fetch (capped concurrency) read newer state. That
        // residual is narrow and self-heals: the next wave out-ticks the poll, and the poll keeps
        // refetching while `!mergeable`. True per-key issue stamping would need a main-actor hop per
        // fetch, which isn't worth it for a transient, self-correcting gate flip.
        var gateIssueSeq: [PRCheckKey: Int] = [:]
        for plan in plans {
            if case let .full(pr, _) = plan { gateIssueSeq[pr.key] = nextGateWriteSeq() }
        }
        let jobs = plans.map { plan in
            AccountJob(accountID: plan.pr.key.accountID) { try await (pr: plan.pr, state: Self.fetchState(plan)) }
        }
        var pending = pendingHydration()
        var sinceFlush = 0
        await run(jobs, generation: generation) { fetched in
            // A fresh gate is a successful full fetch (a checks-only carry-over or a failed fetch
            // has no issue tick here, so it leaves the live gate untouched at publish).
            let freshSeq = fetched.state.gate != nil ? gateIssueSeq[fetched.pr.key] : nil
            fold(fetched.state, of: fetched.pr, gateIssueSeq: freshSeq, into: &pending)
            sinceFlush += 1
            if sinceFlush >= Self.checksFlushBatch {
                publishChecks(pending, generation: generation)
                sinceFlush = 0
            }
        }
        if sinceFlush > 0 {
            publishChecks(pending, generation: generation)
        }
    }

    /// One PR's hydration plan: a full detail+reviews+checks fetch, or — for a PR unchanged since
    /// its last hydration — a cheap checks-only refresh reusing the cached head and gate.
    enum FetchPlan {
        case full(PRFetch, mergeInfo: RepoMergeInfo?)
        case checksOnly(PRFetch, head: PullRequestDetail.Head, gate: PRGate)

        var pr: PRFetch {
            switch self {
            case let .checksOnly(pr, _, _),
                 let .full(pr, _): pr
            }
        }
    }

    /// Resolve each PR's plan: checks-only when its gate is still current (see `reusableMark`),
    /// else a full refetch. Reads actor state, so it runs before the jobs are started.
    private func fetchPlans(for prs: [PRFetch], mergeInfoByKey: [PRCheckKey: RepoMergeInfo]) -> [FetchPlan] {
        prs.map { pr in
            if let mark = reusableMark(for: pr), let gate = prGates[pr.key] {
                .checksOnly(pr, head: mark.head, gate: gate)
            } else {
                .full(pr, mergeInfo: mergeInfoByKey[pr.key])
            }
        }
    }

    /// Execute one plan off-actor. Throws on a rate limit only.
    nonisolated static func fetchState(_ plan: FetchPlan) async throws -> PRState {
        switch plan {
        case let .full(pr, mergeInfo):
            try await fetchPRState(for: pr.issue, login: pr.login, mergeInfo: mergeInfo, using: pr.api)
        case let .checksOnly(pr, head, gate):
            try await fetchChecksState(
                repo: pr.issue.repositorySlug, number: pr.issue.number, head: head, cachedGate: gate, using: pr.api
            )
        }
    }

    /// The hydration maps a drain accumulates before publishing, bundled so the fold/publish
    /// helpers stay within the parameter-count limit.
    struct PendingHydration {
        var checks: [PRCheckKey: PRChecks]
        var gates: [PRCheckKey: PRGate]
        var marks: [PRCheckKey: HydrationMark]
        var diffs: [PRCheckKey: PRDiffStat]
        /// Issue-time write-clock ticks for the keys this wave *freshly* re-fetched a gate for (a
        /// successful full fetch — not a checks-only carry-over or a failed fetch). Only these keys
        /// are eligible to overwrite the live gate at publish, and only when their tick beats the
        /// live `prGateSeq` (so a merge-poll write issued later is preserved, #84).
        var freshGateSeq: [PRCheckKey: Int] = [:]
    }

    /// Where a drain starts from: the (already pruned) live maps, so absent keys stay absent.
    private func pendingHydration() -> PendingHydration {
        PendingHydration(checks: prChecks, gates: prGates, marks: prHydrationMark, diffs: prDiffStats)
    }

    /// Fold one completed PR's resolved state into the pending hydration maps, firing a pass/fail
    /// banner on a real check observation. A `nil` checks result clears the decorative dot but
    /// leaves the `checkBaselines` entry untouched, so a transient fetch error can't swallow the next
    /// real pass→fail transition (bug #3). So does a carried-over row, which announces nothing.
    private func fold(
        _ state: PRState,
        of pr: PRFetch,
        gateIssueSeq: Int?,
        into pending: inout PendingHydration
    ) {
        let key = pr.key
        pending.gates[key] = state.gate
        // Carry the fetch's issue tick so publish can compare its recency against a concurrent
        // merge-poll write for the same key (#84). `nil` for a checks-only carry-over or a failed
        // fetch — those leave the live gate (and its stamp) untouched at publish.
        if let gateIssueSeq {
            pending.freshGateSeq[key] = gateIssueSeq
        }
        if let resolved = state.checks, let head = state.head, !pr.isCarriedOver {
            notifyCheckStatusChange(key: key, pr: pr.issue, new: .init(status: resolved.status, headSHA: head.sha))
        }
        pending.checks[key] = state.checks
        // Only a fetched detail has the numbers; until the next one the last ones hold.
        if let diff = state.diff { pending.diffs[key] = diff }
        // The mark counts as a reuse hint only after a real hydration (a head came back, and with it
        // a gate) with a known `updated_at`. A failed detail fetch is fully retried, but keeps the
        // head it had, because the live gate stays as well. On a checks-only refresh the gate/head
        // are the carried-over cached ones, so the mark just renews unchanged.
        if let head = state.head ?? pending.marks[key]?.head {
            let hydratedAt = state.head == nil ? nil : pr.issue.updatedAt
            pending.marks[key] = HydrationMark(updatedAt: hydratedAt ?? .distantPast, head: head)
        }
    }

    /// Publish a hydration batch as single whole-map assignments (one view invalidation each),
    /// unless a newer wave has superseded this one. The marks are view-invisible but published here
    /// too so they stay consistent with the gates/checks they describe.
    ///
    /// Checks are reassigned wholesale from the batch, and so are marks, except for one that
    /// `refreshPRState` set meanwhile for a PR the batch knows nothing about. **Gates merge by issue-time
    /// recency** onto the live map: only keys this wave *freshly* re-fetched (`freshGateSeq`)
    /// overwrite the live gate, and only when their issue tick beats the live `prGateSeq`. This
    /// keeps a merge-readiness poll's write that read newer state from being clobbered by a wave
    /// fetch that read older state but folded later (#84), while a wave fetch that genuinely read
    /// newer state still wins. Keys the wave didn't freshly fetch (a checks-only carry-over, or a
    /// failed fetch) keep their live gate rather than blanking it on a transient miss.
    private func publishChecks(_ pending: PendingHydration, generation: Int) {
        guard checksGeneration == generation else { return }
        var gates = prGates
        var seqs = prGateSeq
        for (key, seq) in pending.freshGateSeq where seq > (seqs[key] ?? .min) {
            if let gate = pending.gates[key] {
                gates[key] = gate
                seqs[key] = seq
            }
        }
        prGates = gates
        prGateSeq = seqs
        prChecks = pending.checks
        prDiffStats = pending.diffs
        prHydrationMark.merge(pending.marks) { _, hydrated in hydrated }
    }
}
