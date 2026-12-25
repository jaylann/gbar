import Foundation
import Observation

/// Central app state: who's signed in, where the API lives, and the latest results.
/// v1 refreshes by polling `/search/issues` per account and merging; the store is the seam
/// where richer data sources (checks, notifications, a webhook backend) attach — see
/// docs/PRODUCT.md. Model types live in `AppStoreModels.swift`; loading helpers in
/// `AppStoreLoading.swift`; quick actions in `AppStoreQuickActions.swift`.
@MainActor
@Observable
final class AppStore {
    /// Every connected account. `isSignedIn` is derived from this (plus a not-yet-migrated
    /// legacy token). Metadata is persisted to UserDefaults; tokens live in the Keychain.
    private(set) var accounts: [Account] = []
    /// Full merged results across all accounts. The account filter is applied into the cached
    /// projections below (not on every view read), so switching accounts is instant.
    private(set) var sections: [LoadedSection] = [] {
        didSet { recomputeSectionProjections() }
    }

    /// The signed-in users' notification inboxes (`GET /notifications`), tagged by account.
    /// Loaded best-effort alongside sections so a notifications failure never blanks the lists.
    private(set) var notifications: [AccountNotification] = [] {
        didSet { recomputeNotificationProjection() }
    }

    /// Accounts whose token GitHub refuses to show an inbox for (403): a fine-grained token, or a
    /// classic one without the `notifications` scope. Everything else works for them, so this is
    /// not an error — the Inbox tab explains it (see `inaccessibleInboxAccounts`).
    var inboxInaccessibleAccounts: Set<Account.ID> = []

    /// Accounts whose search results leave out organizations that want the token authorized for
    /// single sign-on. Like a refused inbox this is no error; views read `ssoNotice`.
    var ssoLimitedAccounts: Set<Account.ID> = []

    /// When each account's last successful inbox fetch *started*. "Mark all read" sends it along so
    /// GitHub leaves threads alone that arrived after what the user is looking at.
    @ObservationIgnored
    var inboxFetchedAt: [Account.ID: Date] = [:]

    /// Cached account-filtered projections the menu renders from — the PRs/Issues tab sections and
    /// the visible notification inbox. Recomputed by the `recompute*` helpers in `AppStoreProjections`
    /// only when `sections`, `notifications`, or `accountFilter` change, so a view body pass (e.g.
    /// every search keystroke or incremental CI hydration write) reads them instead of re-filtering
    /// the whole result set each frame. Written only by those helpers; views read only.
    var prSections: [LoadedSection] = []
    var issueSections: [LoadedSection] = []
    var visibleNotifications: [AccountNotification] = []

    /// Best-effort CI status per PR, keyed by `(accountID, prID)`. Kept in a side map (not on
    /// `LoadedSection`) because it's hydrated asynchronously after the initial load and is
    /// decorative — a failure here never blocks the list or surfaces an error. Written only by
    /// the hydration wave (`AppStoreHydration.swift`) and the reset sites here; views read only.
    var prChecks: [PRCheckKey: PRChecks] = [:]
    /// Best-effort action gate per PR, keyed like `prChecks`. Decides whether the hover
    /// Approve/Merge buttons show; hydrated in the same wave as `prChecks`. Absent = not yet
    /// hydrated → the row stays optimistic (buttons show). Written only by the hydration wave
    /// and the reset sites here; views read only.
    var prGates: [PRCheckKey: PRGate] = [:]
    /// Changed lines per PR, keyed and hydrated like `prChecks`. Views read `diffStat(for:)`.
    var prDiffStats: [PRCheckKey: PRDiffStat] = [:]
    /// Monotonic clock for `prGates` writes. Both writers — the hydration wave's fresh full-fetch
    /// (`publishChecks`) and the merge-readiness poll's single-key write (`refreshPRState`) — take
    /// a tick when they *issue* their detail fetch, so a batch republish can resolve each key by
    /// which fetch read the newer server state instead of clobbering a fresher gate with a staler
    /// one (#84). Issue-time, not commit-time: the wave's full fetch folds only after its slow
    /// checks/reviews legs, so a fetch that observed an older gate can commit *after* a fresher
    /// poll write — issue order is the honest recency signal. Bookkeeping, never read from a view.
    @ObservationIgnored
    var gateWriteClock = 0
    /// The `gateWriteClock` issue tick of the fetch whose result currently sits in `prGates[key]`
    /// (see `gateWriteClock`). Pruned alongside `prGates`.
    @ObservationIgnored
    var prGateSeq: [PRCheckKey: Int] = [:]
    /// What each PR looked like at its last successful hydration — the `updated_at` we hydrated
    /// against and the head commit. Lets the next wave skip the detail/reviews refetch for a PR that
    /// hasn't changed (see `reusableMark(for:)`), and pins a merge to the commit its gate is about.
    /// Never read from a view, so it's `@ObservationIgnored`.
    @ObservationIgnored
    var prHydrationMark: [PRCheckKey: HydrationMark] = [:]
    /// Until when each account's CI loading pauses because its GraphQL budget is spent (see
    /// `fetchBatch`). That is a budget of its own, so `rateLimitedUntil` has nothing to do with it.
    @ObservationIgnored
    var graphQLPausedUntil: [Account.ID: Date] = [:]
    /// Cache of the viewer's merge signals per repo (push access + allowed strategies), keyed
    /// `"\(accountID)\n\(slug)"`. Filled lazily during hydration so we don't refetch
    /// `GET /repos/{repo}` every poll; a repo's permissions/settings rarely change within a
    /// session (and are refreshed on relaunch). Mutated by the hydration helpers in
    /// `AppStoreHydration.swift`, so it's internal (not `private`).
    var repoMergeInfo: [String: RepoMergeInfo] = [:]
    /// The `owner/name` slugs each account has starred (lowercased for case-insensitive
    /// membership), keyed by account. A cross-tab signal: rows on a starred repo get a marker,
    /// and the "Starred" filter narrows every tab to them. Loaded best-effort alongside sections.
    var starredByAccount: [Account.ID: Set<String>] = [:]
    /// Recent Actions workflow runs across the watched repos (see `watchlist`), sorted newest-first.
    /// Every account's own rows, so a run several accounts can see is in here several times; views
    /// read `visibleActionRuns`. Written only by the repo-feeds hydration wave
    /// (`AppStoreRepoFeeds.swift`) and the reset sites here, so it's internal (not `private(set)`).
    var actionRuns: [AccountActionRun] = []
    /// Recent releases across the watched repos, kept like `actionRuns` and written by the same
    /// wave; views read `visibleReleases`.
    var releases: [AccountRelease] = []
    /// Watched repos (lowercased slugs) that no account could find as of the last wave. Views read
    /// `watchRepoIssue(_:)`.
    var missingWatchRepos: Set<String> = []
    /// Which watched repos an account turned out not to see, so that not every poll asks again (see
    /// `RepoRefusal`).
    @ObservationIgnored
    var repoRefusals: [RepoKey: RepoRefusal] = [:]
    /// Bumped on every repo-feeds wave (and on account add/remove/sign-out) so a slow in-flight
    /// wave can detect it's stale and drop its writes — mirrors `checksGeneration`.
    var repoFeedsGeneration = 0
    /// The single in-flight repo-feeds (Actions + Releases) hydration wave, if any.
    var repoFeedsTask: Task<Void, Never>?
    /// True once the first repo-feeds wave has completed — lets the Actions/Releases tabs tell
    /// "still loading" (skeleton) apart from "loaded and empty" (caught-up / add-repos nudge).
    /// Written by the wave and the reset sites, so it's internal.
    var hasLoadedRepoFeeds = false
    var isRefreshing = false
    var lastErrorMessage: String?
    /// When GitHub last rate-limited us (from `Retry-After` / `X-RateLimit-Reset`), the time access
    /// is expected back. The poll loop and every refresh the user didn't ask for hold off until
    /// then (see `isRateLimited`); `nil` when not rate-limited. Recomputed every refresh, and
    /// raised by a CI hydration wave that runs into a limit of its own.
    var rateLimitedUntil: Date?
    /// Every account whose session is gone: its token was rejected (401), or is missing from the
    /// Keychain. Views read `sessionExpired`, `expiredAccount` and `isSessionExpired(_:)` (see
    /// `AppStore+Reauth`); written by the refresh, by user actions and by `reconnect`.
    var expiredAccountIDs: Set<Account.ID> = []
    /// Progress of an in-place device-flow reconnect. `.idle` except while one is running (or just
    /// failed). Driven by `reconnect(accountID:openURL:)` in `AppStore+Reauth`.
    var reauthStatus: ReauthStatus = .idle
    /// The account `reauthStatus` is about; `nil` while that is `.idle`. One reconnect runs at a
    /// time, however many accounts are expired.
    var reauthAccountID: Account.ID?
    /// The reconnect a view started, so it can be cancelled.
    @ObservationIgnored
    var reconnectTask: Task<Void, Never>?
    /// Where adding an account stands, and the task doing it (see `AppStore+AddAccount`).
    var signInStatus: SignInStatus = .idle
    @ObservationIgnored
    var signInTask: Task<Void, Never>?
    /// True once at least one refresh has completed — lets the UI tell "first load"
    /// (show a skeleton) apart from "loaded and genuinely empty" (show caught-up).
    private(set) var hasLoaded = false

    /// A legacy single-token credential (`"github.token"`) awaiting migration into an
    /// `Account`. Resolved lazily on the next refresh (needs `currentUser()` to learn the
    /// login). Keeps `isSignedIn` true across the async migration so the UI doesn't flash the
    /// sign-in prompt.
    var pendingLegacyToken: String?

    /// GitHub API base — the default host for new github.com accounts and the base used to
    /// migrate a legacy token. Per-account hosts live on `Account.apiBaseURL`.
    var apiBaseURL: URL {
        didSet { defaults.set(apiBaseURL.absoluteString, forKey: Self.apiBaseURLKey) }
    }

    static let apiBaseURLKey = "gbar.apiBaseURL"

    /// The OAuth App client ID last used for a device-flow sign-in. A **public** identifier (not
    /// a secret — those live in the Keychain), so it's persisted in UserDefaults, letting the 401
    /// "Reconnect" re-run the device flow in place without the user re-entering it. Defaults to
    /// the build's baked client ID (blank on self-host builds until the user supplies one).
    var oauthClientID: String {
        didSet { defaults.set(oauthClientID, forKey: Self.oauthClientIDKey) }
    }

    static let oauthClientIDKey = "gbar.oauthClientID"

    /// The active account filter (`nil` = All). Persisted so the chosen scope survives relaunch.
    var accountFilter: Account.ID? {
        didSet {
            if let accountFilter {
                defaults.set(accountFilter, forKey: Self.accountFilterKey)
            } else {
                defaults.removeObject(forKey: Self.accountFilterKey)
            }
            // The filter feeds both projections, so re-derive both when it changes.
            recomputeSectionProjections()
            recomputeNotificationProjection()
        }
    }

    static let accountFilterKey = "gbar.accountFilter"
    static let accountsKey = "gbar.accounts"

    /// Background auto-refresh cadence in seconds; 0 disables polling. Changing it restarts
    /// the poll loop at the new interval. Persisted like `apiBaseURL`.
    var pollInterval: TimeInterval {
        didSet {
            defaults.set(pollInterval, forKey: Self.pollIntervalKey)
            startPolling()
        }
    }

    static let pollIntervalKey = "gbar.pollInterval"

    /// The single in-flight poll loop, if any. `@MainActor`-isolated like the rest of the store.
    var pollTask: Task<Void, Never>?

    /// The single in-flight refresh, if any. Makes `refresh()` single-flight: concurrent callers
    /// (poll loop, menu open, manual button, reconnect, account-add) coalesce onto this one run
    /// instead of starting overlapping refreshes whose @MainActor-interleaved awaits would clobber
    /// each other's partial state (`sections`, notification baselines, CI generation). See #10.
    var refreshTask: Task<Void, Never>?

    /// Bumped on every hydration wave (and on account add/remove/sign-out) so a slow, in-flight
    /// CI hydration from a previous refresh can detect it's stale and drop its writes instead of
    /// clobbering fresher results — or repopulating `prChecks` after sign-out.
    var checksGeneration = 0

    /// The single in-flight CI hydration wave, if any. Cancelled when a new wave starts and on
    /// sign-out so stale check-runs requests stop firing with a removed token.
    var checksTask: Task<Void, Never>?

    /// The background poll started after an approval to reveal Merge once GitHub finishes
    /// recomputing the PR's `mergeable_state` (which lags the approval by seconds). Kept off the
    /// approve call's own async path so the inline composer closes immediately instead of spinning
    /// for the whole poll. Cancelled on sign-out and superseded by the next approval.
    var mergeReadinessTask: Task<Void, Never>?

    /// Max concurrent PR-detail+check-runs fetches during CI hydration — this is an N+1 over
    /// the PR list (two requests each), so cap it to stay friendly to GitHub's rate limit.
    static let checksConcurrency = 5

    /// How many hydration completions to accumulate before publishing them to `prChecks`/`prGates`
    /// in one batched assignment. Each publish invalidates every view reading those maps, so
    /// batching keeps the post-open wave to a handful of render passes instead of one per PR while
    /// still revealing CI state progressively.
    static let checksFlushBatch = 8

    /// Whether the CI/gate hydration wave uses the batched GraphQL query (`pullRequestBatch`,
    /// one round-trip per account) instead of the per-PR REST triple. On by default; any GraphQL
    /// failure (a GHE server missing a field, a transport error) auto-falls-back to the REST path
    /// per account. Tests flip it to `false` to exercise the REST short-circuit path directly.
    @ObservationIgnored
    var useGraphQLBatch = true

    /// Persistence backend for all non-secret state (the `didSet` writes above/below).
    /// `.standard` in the app; the test init substitutes an isolated, wiped suite so store
    /// mutations in tests can never leak into the real `dev.lanfermann.gbar` domain.
    let defaults: UserDefaults

    /// Builds the API client used by `refresh()`. Overridable so tests can inject a fake
    /// `GitHubAPI` without touching the network; defaults to the live `GitHubClient`.
    @ObservationIgnored
    var makeAPI: @Sendable (_ baseURL: URL, _ token: String) -> GitHubAPI = { GitHubClient(baseURL: $0, token: $1) }

    /// Builds the device-flow actor used by add-account and reconnect. Overridable so tests
    /// can hand back a client wired to a mocked `URLSession`; defaults to the live client.
    @ObservationIgnored
    var makeDeviceFlowClient: @Sendable (_ clientID: String, _ webBaseURL: URL) -> DeviceFlowClient =
        { DeviceFlowClient(clientID: $0, webBaseURL: $1) }

    /// Suspends for a duration between poll attempts. Overridable so tests can run the
    /// post-approve poll to completion instantly; defaults to a real `Task.sleep`. Never read from
    /// a view body, so it needs no `@ObservationIgnored`.
    var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    /// Reads an account's token. Injectable so tests avoid the Keychain; defaults to the
    /// per-account Keychain key.
    @ObservationIgnored
    var tokenForAccount: @Sendable (_ account: Account) -> String? = { KeychainStore.get($0.keychainKey) }

    /// Persists a token under a Keychain key. Injectable for tests.
    @ObservationIgnored
    var storeToken: @Sendable (_ token: String, _ key: String) throws -> Void = { try KeychainStore.set($0, for: $1) }

    /// Removes a token by Keychain key. Injectable for tests.
    @ObservationIgnored
    var deleteToken: @Sendable (_ key: String) -> Void = { KeychainStore.remove($0) }

    // MARK: Desktop notifications

    /// Posts native desktop banners. Injected by the app (`StatusItemController`) so the store
    /// stays testable — tests substitute a spy. Nil in tests that don't exercise notifications.
    @ObservationIgnored
    var notifier: (any DesktopNotifying)?

    /// Last observed OS-level notification authorization; nil until first queried. Not
    /// persisted — always re-read live so it tracks System Settings.
    var notificationAuthStatus: NotificationAuthStatus?

    // MARK: Wake and network recovery

    /// Reports that the Mac woke up or the network came back. Injected by the app
    /// (`StatusItemController`) like `notifier`; nil in tests that don't exercise it.
    @ObservationIgnored
    var recoveryMonitor: (any RecoveryMonitoring)? {
        didSet { recoveryMonitor?.onRecovery = { [weak self] in self?.recoveryDetected() } }
    }

    /// The pending or running refresh after a recovery signal (see `recoveryDetected`).
    @ObservationIgnored
    var recoveryTask: Task<Void, Never>?

    // MARK: Launch at login

    /// Registers/unregisters gbar as a macOS login item. Injected by the app
    /// (`StatusItemController`) so the store stays testable — a real `SMAppService` call in a
    /// unit-test bundle would target the test runner. Nil in tests that don't exercise it.
    @ObservationIgnored
    var launchAtLogin: (any LaunchAtLoginManaging)?

    /// Observable mirror of the login-item state the Settings toggle binds to. Not persisted —
    /// the OS owns the truth (`SMAppService.mainApp.status`), so it's re-read live via
    /// `refreshLaunchAtLoginStatus()`, tracking changes made in System Settings. Inline default
    /// lets the test-only init skip it.
    var launchAtLoginEnabled = false
    /// Why the toggle isn't where the user last put it, ready to show next to it.
    var launchAtLoginError: String?

    /// Master switch for desktop notifications, plus per-category toggles. All default on;
    /// persisted like `apiBaseURL`. Inline defaults let the test-only init skip them.
    var notificationsEnabled = true {
        didSet { defaults.set(notificationsEnabled, forKey: Self.notificationsEnabledKey) }
    }

    var notifyInbox = true {
        didSet { defaults.set(notifyInbox, forKey: Self.notifyInboxKey) }
    }

    var notifySections = true {
        didSet { defaults.set(notifySections, forKey: Self.notifySectionsKey) }
    }

    var notifyChecks = true {
        didSet { defaults.set(notifyChecks, forKey: Self.notifyChecksKey) }
    }

    static let notificationsEnabledKey = "gbar.notificationsEnabled"
    static let notifyInboxKey = "gbar.notifyInbox"
    static let notifySectionsKey = "gbar.notifySections"
    static let notifyChecksKey = "gbar.notifyChecks"

    /// Which sources feed the menu-bar badge count (`BadgeSource` raw values). Defaults to
    /// review-requested only — the sharpest "someone is waiting on you" signal. The badge is
    /// derived from this in `badgeCount`/`badgeBreakdown` (see `AppStoreProjections`), so the
    /// status item re-renders the instant it changes. Persisted as a plain string array; the
    /// inline default lets the test-only init skip it.
    var badgeSources: Set<String> = [BadgeSource.reviewRequested.rawValue] {
        didSet { defaults.set(Array(badgeSources), forKey: Self.badgeSourcesKey) }
    }

    static let badgeSourcesKey = "gbar.badgeSources"

    /// Notification baselines, kept per account so ids never collide across hosts. See
    /// `AppStoreNotifications.swift` for the diff + seeding logic.
    ///
    /// - `sectionBaselines`: what each saved query last answered, and to which search text. Per
    ///   query so a single failed section can be preserved independently of its siblings. No entry
    ///   (or another text) means the next answer is the first, which seeds silently.
    /// - `inboxBaselines`: the newest thread activity seen in each inbox, and which threads were
    ///   unread. No entry means not seeded.
    /// - `checkBaselines`: last observed CI status per `(account, PR)`, and for which commit.
    /// - `lastSectionPollDate`: when the last *successful* section poll ran. Gates the section
    ///   recency filter — after a gap longer than the recency window (sleep/outage/polling off)
    ///   the filter is skipped so a genuinely-new item isn't dropped just for predating the gap.
    var sectionBaselines: [SectionKey: SectionBaseline] = [:]
    var inboxBaselines: [Account.ID: NotificationDiff.InboxBaseline] = [:]
    var checkBaselines: [PRCheckKey: NotificationDiff.CheckBaseline] = [:]
    var lastSectionPollDate: Date?

    /// User-editable menu sections. Seeded from `SearchQuery.defaults` on first launch;
    /// persisted as JSON so custom queries and ordering survive relaunches.
    var savedQueries: [SearchQuery.Section] {
        didSet { persistJSON(savedQueries, forKey: Self.savedQueriesKey) }
    }

    static let savedQueriesKey = "gbar.savedQueries"

    /// The repos (as `owner/name` slugs) to iterate for the per-repo surfaces — Actions runs and
    /// Releases. Explicit and user-curated (Settings ▸ Watchlist): this is the *authoritative*
    /// scope for those tabs, deliberately not the starred set, so the per-repo request fan-out
    /// stays bounded and predictable. Persisted as JSON like `savedQueries`.
    var watchlist: [String] {
        didSet { persistJSON(watchlist, forKey: Self.watchlistKey) }
    }

    static let watchlistKey = "gbar.watchlist"

    /// Shared persistence path for the JSON-backed preferences (`savedQueries`, `watchlist`):
    /// encode to `defaults`, logging rather than throwing on the (unexpected) encode failure.
    private func persistJSON(_ value: some Encodable, forKey key: String) {
        do {
            try defaults.set(JSONEncoder().encode(value), forKey: key)
        } catch {
            Log.store.error("\(key, privacy: .public) encode failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    var isSignedIn: Bool {
        !accounts.isEmpty || pendingLegacyToken != nil
    }

    init() {
        defaults = .standard
        if let stored = defaults.string(forKey: Self.apiBaseURLKey), let url = URL(string: stored) {
            apiBaseURL = url
        } else {
            apiBaseURL = AppConfig.defaultAPIBaseURL
        }
        // Restore the last-used OAuth client ID, falling back to the build's baked one (blank on
        // self-host builds). Public identifier, so UserDefaults is fine.
        oauthClientID = defaults.string(forKey: Self.oauthClientIDKey) ?? AppConfig.bakedClientID ?? ""
        // Validate the restored value against the known intervals so a corrupt/legacy default
        // (e.g. a tiny 0.001 that would spin the loop hot) can't reach the poll loop.
        if defaults.object(forKey: Self.pollIntervalKey) != nil,
           let stored = PollInterval(rawValue: defaults.double(forKey: Self.pollIntervalKey))
        {
            pollInterval = stored.rawValue
        } else {
            pollInterval = PollInterval.m1.rawValue
        }
        // Key absent → first launch, seed defaults. Key present (even if `[]`) → the user
        // may have intentionally cleared the list, so respect it and don't resurrect defaults.
        savedQueries = defaults.data(forKey: Self.savedQueriesKey)
            .map(Self.decodeSavedQueries) ?? SearchQuery.defaults
        // Watchlist starts empty — the Actions/Releases tabs prompt the user to add repos.
        if let data = defaults.data(forKey: Self.watchlistKey) {
            do {
                watchlist = try JSONDecoder().decode([String].self, from: data)
            } catch {
                Log.store.error("watchlist decode failed: \(error.localizedDescription, privacy: .public)")
                watchlist = []
            }
        } else {
            watchlist = []
        }
        restorePreferences()
        restorePersistedAccounts()
        startPolling()
    }

    /// Restore the simple toggle/choice preferences from `defaults`. Absence of a key means
    /// first launch, so each falls back to its inline default (notifications on; badge shows
    /// review-requested only).
    private func restorePreferences() {
        notificationsEnabled = defaults.object(forKey: Self.notificationsEnabledKey) as? Bool ?? true
        notifyInbox = defaults.object(forKey: Self.notifyInboxKey) as? Bool ?? true
        notifySections = defaults.object(forKey: Self.notifySectionsKey) as? Bool ?? true
        notifyChecks = defaults.object(forKey: Self.notifyChecksKey) as? Bool ?? true
        if let stored = defaults.stringArray(forKey: Self.badgeSourcesKey) {
            badgeSources = Set(stored)
        }
    }

    /// Restore connected accounts (metadata only; tokens stay in the Keychain), the account
    /// filter (dropped if it no longer names a live account), and stage any legacy single-token
    /// credential for migration on the next refresh.
    private func restorePersistedAccounts() {
        if let data = defaults.data(forKey: Self.accountsKey) {
            accounts = Self.decodePersistedAccounts(from: data)
        }
        if let filter = defaults.string(forKey: Self.accountFilterKey),
           accounts.contains(where: { $0.id == filter })
        {
            accountFilter = filter
        }
        // Legacy single-token upgrade: defer resolution (needs `currentUser()`) to the first
        // refresh, but keep the token so `isSignedIn` is already true.
        if accounts.isEmpty, let token = KeychainStore.get(Credential.keychainKey) {
            pendingLegacyToken = token
        }
    }

    #if DEBUG
    /// Test-only initializer: fixed base URL, already-connected accounts, an injectable API
    /// factory, and a constant token per account. Persistence goes to an isolated, wiped
    /// defaults suite — never the real app domain (a suite of `AppStore` tests once overwrote
    /// the live account list and client ID through the `didSet` writes).
    init(
        apiBaseURL: URL,
        accounts: [Account],
        makeAPI: @escaping @Sendable (URL, String) -> GitHubAPI,
        token: String = "test-token"
    ) {
        let suiteName = "dev.lanfermann.gbar.tests"
        let suite = UserDefaults(suiteName: suiteName) ?? .standard
        suite.removePersistentDomain(forName: suiteName)
        defaults = suite
        self.apiBaseURL = apiBaseURL
        oauthClientID = ""
        pollInterval = PollInterval.off.rawValue
        savedQueries = SearchQuery.defaults
        watchlist = []
        self.accounts = accounts
        self.makeAPI = makeAPI
        tokenForAccount = { _ in token }
    }
    #endif
}

// MARK: - Refresh

extension AppStore {
    /// Single-flight refresh. Concurrent callers coalesce onto one in-flight run so their
    /// `@MainActor`-interleaved awaits can't clobber each other's partial state (#10).
    ///
    /// Pass `force: true` when the caller has just changed credential/account state that the
    /// in-flight run was built from a now-stale snapshot of (e.g. `reconnect` after storing a
    /// fresh token). Force supersedes the in-flight run — cancels it and starts a fresh one —
    /// rather than coalescing onto a result computed from the old token.
    ///
    /// Without `isAutomatic` the user asked for this, with the refresh button or by signing in. Then
    /// it also looks again for the watched repos an account couldn't see so far.
    func refresh(force: Bool = false, isAutomatic: Bool = false) async {
        if !isAutomatic { repoRefusals = [:] }
        if let existing = refreshTask {
            // Force supersedes the stale run (cancel + let it unwind — it drops its writes on
            // `Task.isCancelled`); otherwise coalesce onto it and return.
            if force { existing.cancel() }
            await existing.value
            if !force { return }
            // Two concurrent `force` callers both awaited `existing`; the main actor resumes them
            // one at a time, so by the time this one runs a peer may have already installed a fresh
            // run (there's no suspension between its resume and its `refreshTask = task`). Coalesce
            // onto that run rather than starting a third overlapping wave.
            if let current = refreshTask, current != existing {
                await current.value
                return
            }
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performRefresh()
        }
        refreshTask = task
        await task.value
        // Only clear if a newer run (a concurrent `force` refresh) hasn't already replaced ours.
        if let current = refreshTask, current == task { refreshTask = nil }
    }

    /// Refresh every section for every account and merge the results. Accounts are fetched
    /// concurrently in a `TaskGroup`; the merged data is kept whole and the account filter is
    /// applied only in the view-facing projections, so switching accounts needs no refetch.
    private func performRefresh() async {
        let legacyExpired = await migrateLegacyCredentialIfNeeded()
        guard !accounts.isEmpty else {
            // A legacy token that was definitively rejected (401) is dropped in the migration, so
            // `isSignedIn` falls to false and the UI shows the sign-in prompt rather than a
            // permanent first-load skeleton. Surface why, and mark the first load complete.
            if legacyExpired {
                lastErrorMessage = "Your saved sign-in expired — please sign in again."
            }
            // End the first-load skeleton only when we're genuinely signed out now (the dead
            // legacy token was dropped). A still-pending token after a *transient* migration
            // failure keeps the skeleton so the next poll's retry isn't superseded by an empty state.
            if !isSignedIn { hasLoaded = true }
            return
        }
        // The previous error state stays up until this run has an answer (`applyErrorState`).
        // Clearing it here would show "Nothing needs you right now" for the length of every refresh
        // to someone who is offline or signed out.
        isRefreshing = true
        defer { isRefreshing = false }

        // One API client per account, reused for both the section load and CI hydration.
        let apis = currentAPIs()
        let queries = savedQueries
        var loadsByAccount: [Account.ID: AccountLoad] = [:]
        await withTaskGroup(of: AccountLoad.self) { group in
            for account in accounts {
                guard let api = apis[account.id] else {
                    loadsByAccount[account.id] = .withoutToken(account)
                    continue
                }
                group.addTask { await Self.load(account: account, api: api, queries: queries) }
            }
            for await load in group {
                loadsByAccount[load.account.id] = load
            }
        }

        // Superseded while fetching — sign-out cancelled us, or a `force` refresh replaced us?
        // Drop our writes instead of clobbering fresher (or signed-out) state, mirroring the
        // `checksGeneration` staleness guard used for CI hydration.
        guard !Task.isCancelled else { return }

        // Diff against the previous poll and fire banners for new section items / inbox threads
        // before the merged data replaces the store's state. Both read `loadsByAccount` directly
        // so they can tell a genuinely-empty result apart from a failed one (which must not
        // advance/seed that account's baseline). CI-status banners fire later, at hydration
        // completion (see `hydrateChecks`).
        notifyNewSectionItems(loads: loadsByAccount, queries: queries)
        notifyNewInboxItems(loads: loadsByAccount)

        sections = mergeSections(loadsByAccount, queries: queries)
        notifications = mergeNotifications(loadsByAccount)
        mergeInboxAccess(loadsByAccount)
        mergeSSOLimits(loadsByAccount, queries: queries)
        mergeStarred(loadsByAccount)
        applyErrorState(from: loadsByAccount)

        // An account that stopped answering would only stall the many more hydration requests too.
        // Leaving it out keeps what is known about its PRs and feeds.
        kickOffHydration(apis: apis.filter { loadsByAccount[$0.key]?.failures.endsLoad != true })
        hasLoaded = true
    }

    /// Fire the non-blocking CI + per-repo-feed hydration waves, unless we're rate-limited — those
    /// are an N+1 over the PR list, so skipping them while limited avoids digging the hole deeper
    /// (the sections/notifications that already loaded still show; feeds rehydrate next poll).
    private func kickOffHydration(apis: [Account.ID: GitHubAPI]) {
        guard !hydrationSkippedForRateLimit() else { return }
        hydrateChecks(for: sections, apis: apis)
        hydrateRepoFeeds(apis: apis)
    }

    /// A client for every account that has a token. One without is missing here.
    private func currentAPIs() -> [Account.ID: GitHubAPI] {
        accounts.reduce(into: [:]) { apis, account in
            apis[account.id] = tokenForAccount(account).map { makeAPI(account.apiBaseURL, $0) }
        }
    }

    /// Any expired session surfaces the reconnect prompt; otherwise the first other error message
    /// (in account order) wins.
    private func applyErrorState(from loads: [Account.ID: AccountLoad]) {
        let failures = accounts.compactMap { loads[$0.id]?.failures }
        expiredAccountIDs = Set(accounts.map(\.id).filter { id in
            guard let failures = loads[id]?.failures else { return false }
            // Not being reachable says nothing about the session, so an expired one stays expired.
            return failures.sessionExpired || (failures.isUnreachable && expiredAccountIDs.contains(id))
        })
        settleFailedReconnect()
        // Back off to the latest reset any account reported (nil clears a prior limit).
        rateLimitedUntil = failures.compactMap(\.rateLimitedUntil).max()
        if sessionExpired {
            lastErrorMessage = AuthErrorCopy.sessionExpired
        } else if let until = rateLimitedUntil {
            lastErrorMessage = AuthErrorCopy.rateLimitMessage(until: until)
        } else {
            lastErrorMessage = failures.compactMap(\.message).first
        }
    }

    /// Mark a notification thread read on the server (using its own account's token), then
    /// drop it from the local inbox once the call succeeds (pessimistic). On failure the item
    /// stays put and the error surfaces via `lastErrorMessage`.
    func markRead(_ item: AccountNotification) async {
        guard let api = actionAPI(for: item.account) else { return }
        do {
            try await api.markNotificationRead(threadID: item.notification.id)
            notifications.removeAll { $0.id == item.id }
            forgetUnread([item])
            lastErrorMessage = nil
        } catch {
            // A dead token here means the same thing as on a quick action — flag the account
            // expired and prompt a reconnect rather than a generic, dead-end failure message.
            if case .http(401) = error as? GitHubClient.ClientError {
                markSessionExpired(accountID: item.account.id)
            } else {
                lastErrorMessage = "Couldn't mark notification as read."
            }
            Log.network.error("mark notification read failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Drop the threads that a bulk mark-read covered, unless one has been touched since it was
    /// `listed`: GitHub keeps that one unread. Kept here because `notifications` has a
    /// `private(set)` setter scoped to this file.
    func dropNotifications(_ listed: [AccountNotification]) {
        let versions = Dictionary(listed.map { ($0.id, $0.notification.updatedAt) }) { first, _ in first }
        func isRead(_ thread: AccountNotification) -> Bool {
            versions[thread.id] == thread.notification.updatedAt
        }
        forgetUnread(notifications.filter(isRead))
        notifications.removeAll(where: isRead)
    }

    /// Drop an item (by composite id) from every loaded section — optimistic UI after a merge.
    func removeItem(id: AccountItem.ID) {
        sections = sections.map { section in section.filteringItems { $0.id != id } }
    }
}

// MARK: - Account management

extension AppStore {
    /// Validate a token against `currentUser()`, then connect it as an account. Throws on an
    /// invalid token (so the caller can show an inline error) and leaves state untouched.
    /// `oauthClientID` is the OAuth app the token came from; nil for a pasted token.
    func addAccount(
        token: String,
        kind: Credential.Kind,
        apiBaseURL: URL,
        oauthClientID: String? = nil
    ) async throws {
        let api = makeAPI(apiBaseURL, token)
        let user = try await api.currentUser()
        // Cancelled in just this moment: then the account must not turn up after all.
        try Task.checkCancellation()
        var account = Account(login: user.login, avatarURL: user.avatarURL, kind: kind, apiBaseURL: apiBaseURL)
        account.oauthClientID = oauthClientID
        try storeToken(token, account.keychainKey)
        // Re-adding an existing login (e.g. reconnect) replaces the stale metadata in place.
        forgetAccountReplaced(by: account)
        accounts.removeAll { $0.id == account.id }
        accounts.append(account)
        persistAccounts()
        checksTask?.cancel()
        checksGeneration += 1
        repoFeedsTask?.cancel()
        repoFeedsGeneration += 1
        lastErrorMessage = nil
        forgetExpiry(of: account.id)
        startPolling()
        // Force: a poll refresh may already be in flight, built from the account list *before* this
        // account was appended. A non-force call would coalesce onto it and return, leaving the new
        // account's data unloaded until the next poll (or never, with polling off). Supersede it so
        // the new account loads now — mirroring `reconnect` (#10).
        await refresh(force: true)
    }

    /// Remember the OAuth app an account signs in with, once a reconnect has proved that it works.
    func recordOAuthClientID(_ clientID: String, for id: Account.ID) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[index].oauthClientID = clientID
        persistAccounts()
    }

    /// Remove one account: drop its token, metadata, and all of its merged data. If it was the
    /// filtered account, reset the filter. Removing the last account clears everything.
    func removeAccount(id: Account.ID) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        let account = accounts.remove(at: index)
        deleteToken(account.keychainKey)
        persistAccounts()
        if accountFilter == id { accountFilter = nil }
        forgetExpiry(of: id)
        forgetLoadedData(of: id)
        if accounts.isEmpty {
            resetSignedOutState()
        } else {
            startPolling()
        }
    }

    /// `account` is about to take the place of the one with its id. An id is only a login, so on
    /// another host that is somebody else. Nothing of theirs may stay: a click on one of their rows
    /// would send the new account's token to the old host.
    private func forgetAccountReplaced(by account: Account) {
        guard accounts.contains(where: { $0.id == account.id && !$0.isSameIdentity(as: account) }) else { return }
        forgetLoadedData(of: account.id)
    }

    /// Drop everything loaded for one account and stop what is still loading. Its notification
    /// baselines go as well, so if it is added again it re-seeds silently.
    private func forgetLoadedData(of id: Account.ID) {
        checksTask?.cancel()
        checksGeneration += 1
        repoFeedsTask?.cancel()
        repoFeedsGeneration += 1
        // A post-approve merge-readiness poll captured an `AccountItem` and API client that may
        // belong to this account; cancel it so it stops polling with (and holding) its state. It
        // nils itself only on normal completion, so nil it here.
        mergeReadinessTask?.cancel()
        mergeReadinessTask = nil
        sections = sections.map { section in section.filteringItems { $0.account.id != id } }
        notifications.removeAll { $0.account.id == id }
        prChecks = prChecks.filter { $0.key.accountID != id }
        prGates = prGates.filter { $0.key.accountID != id }
        prGateSeq = prGateSeq.filter { $0.key.accountID != id }
        prHydrationMark = prHydrationMark.filter { $0.key.accountID != id }
        prDiffStats = prDiffStats.filter { $0.key.accountID != id }
        graphQLPausedUntil[id] = nil
        repoMergeInfo = repoMergeInfo.filter { !$0.key.hasPrefix("\(id)\n") }
        starredByAccount[id] = nil
        actionRuns.removeAll { $0.account.id == id }
        releases.removeAll { $0.account.id == id }
        repoRefusals = repoRefusals.filter { $0.key.accountID != id }
        pruneNotificationBaselines(accountID: id)
    }

    /// Sign out of every account at once.
    func signOutAll() {
        for account in accounts {
            deleteToken(account.keychainKey)
        }
        // Clean up any un-migrated legacy token too.
        deleteToken(Credential.keychainKey)
        pendingLegacyToken = nil
        accounts = []
        persistAccounts()
        accountFilter = nil
        checksTask?.cancel()
        checksGeneration += 1
        resetSignedOutState()
    }

    /// Clear all loaded data and stop polling — shared by "remove last account" and "sign out".
    private func resetSignedOutState() {
        stopPolling()
        // Cancel any in-flight refresh so its post-fetch writes (and its `hasLoaded = true`) can't
        // land on the now-signed-out store — it drops them on `Task.isCancelled`. See #10.
        refreshTask?.cancel()
        refreshTask = nil
        checksTask?.cancel()
        checksTask = nil
        mergeReadinessTask?.cancel() // its loop also bails on the now-false `isSignedIn`
        mergeReadinessTask = nil
        checksGeneration += 1
        repoFeedsTask?.cancel()
        repoFeedsTask = nil
        repoFeedsGeneration += 1
        sections = []
        notifications = []
        prChecks = [:]
        prGates = [:]
        prGateSeq = [:]
        prHydrationMark = [:]
        prDiffStats = [:]
        graphQLPausedUntil = [:]
        repoMergeInfo = [:]
        starredByAccount = [:]
        actionRuns = []
        releases = []
        missingWatchRepos = []
        repoRefusals = [:]
        hasLoadedRepoFeeds = false
        hasLoaded = false
        expiredAccountIDs = []
        rateLimitedUntil = nil
        reauthStatus = .idle
        reauthAccountID = nil
        lastErrorMessage = nil
        // Reset every notification baseline so the next sign-in re-seeds silently instead of
        // firing a banner for every pre-existing item.
        resetNotificationBaselines()
        // Drop any un-migrated legacy token too, so removing the last account can't leave
        // `isSignedIn` stuck true (with zero accounts) on a revoked/never-migrated credential.
        pendingLegacyToken = nil
    }

    private func persistAccounts() {
        do {
            let data = try JSONEncoder().encode(accounts)
            defaults.set(data, forKey: Self.accountsKey)
        } catch {
            Log.store.error("accounts encode failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Resolve a legacy single-token credential into an `Account`. Idempotent (no-op once the
    /// pending token is cleared) and non-destructive: on failure the legacy token is left in
    /// place so a later refresh can retry. Device flow has no refresh token, so we don't know
    /// the original `kind` — default to `.oauth` (the common case).
    /// Returns `true` when a pending legacy token was *definitively rejected* (a 401) — the caller
    /// uses that to surface an actionable sign-in state instead of retrying a dead token forever.
    /// A transient failure (network/5xx) returns `false` and leaves the token staged for retry.
    @discardableResult
    func migrateLegacyCredentialIfNeeded() async -> Bool {
        guard let token = pendingLegacyToken else { return false }
        let api = makeAPI(apiBaseURL, token)
        do {
            let user = try await api.currentUser()
            let account = Account(login: user.login, avatarURL: user.avatarURL, kind: .oauth, apiBaseURL: apiBaseURL)
            try storeToken(token, account.keychainKey)
            forgetAccountReplaced(by: account)
            accounts.removeAll { $0.id == account.id }
            accounts.append(account)
            persistAccounts()
            deleteToken(Credential.keychainKey)
            pendingLegacyToken = nil
            Log.auth.info("migrated legacy token to account \(account.login, privacy: .public)")
            return false
        } catch {
            Log.auth.error("legacy token migration failed: \(error.localizedDescription, privacy: .public)")
            // A rejected token can never succeed on retry, and silently re-attempting it every poll
            // leaves the app stuck showing a first-load skeleton (isSignedIn stays true with no
            // account, hasLoaded never flips). Drop it so the sign-in prompt can take over.
            if case .http(401) = error as? GitHubClient.ClientError {
                deleteToken(Credential.keychainKey)
                pendingLegacyToken = nil
                return true
            }
            return false
        }
    }
}
