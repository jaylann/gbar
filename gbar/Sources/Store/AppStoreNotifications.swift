import Foundation

/// Desktop-notification orchestration for `AppStore`: diff each poll's fresh data against the
/// per-account baselines (declared as stored properties on the main type), post banners for
/// what's genuinely new, and advance the baselines. The set math lives in `NotificationDiff`;
/// the stateful, account-aware seeding and preservation live here.
///
/// Two invariants guard against banner spam on transient failures:
/// - A baseline is advanced/seeded only for the `(account, section)` / `account` that actually
///   loaded this poll. A failed load leaves that slice of the baseline untouched (bug #2), so a
///   section that recovers doesn't re-fire its pre-existing items.
/// - Notifications for a slice fire only once it has been *seeded* — its first successful load is
///   silent. A poll that fails never seeds, so the first successful poll after a failed launch
///   diffs against real data, not an empty baseline (bug #1).
extension AppStore {
    // MARK: - Bulk mark read

    /// Mark the whole (account-scoped) inbox read via the bulk endpoint. Respects the active
    /// account filter; ignores the transient reason/search filters (the UI hides this action
    /// while either is active). Covers everything up to the last inbox fetch, older threads beyond
    /// the page cap included; what arrived since then was never shown and stays unread. Pessimistic:
    /// drop an account's notifications only after its PUT succeeds.
    func markAllRead() async {
        var failed = false
        var expired = false
        for inbox in unreadInboxes() {
            // The account may have been removed or replaced while another one had its turn.
            guard accounts.contains(where: inbox.account.isSameIdentity) else { continue }
            guard let api = actionAPI(for: inbox.account) else {
                expired = true
                continue
            }
            do {
                try await api.markAllNotificationsRead(lastReadAt: inbox.fetchedAt)
                dropNotifications(inbox.threads)
            } catch {
                // A 401 means this account's token is dead — flag it for reconnect, matching the
                // per-thread mark-read and quick-action paths, instead of a generic failure.
                if case .http(401) = error as? GitHubClient.ClientError {
                    markSessionExpired(accountID: inbox.account.id)
                    expired = true
                } else {
                    failed = true
                }
                Log.network.error("mark all read failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        // Surface both signals when they co-occur: an expired account (actionable — offers a
        // reconnect) alongside a generic failure on another account. Showing only the expired
        // message would silently drop the generic failure.
        if expired {
            lastErrorMessage = failed
                ? "\(AuthErrorCopy.sessionExpired) Some notifications couldn't be marked read."
                : AuthErrorCopy.sessionExpired
        } else {
            lastErrorMessage = failed ? "Couldn't mark all notifications as read." : nil
        }
    }

    /// One account's inbox as listed at some point, and when that list was requested.
    private struct ListedInbox {
        let account: Account
        let threads: [AccountNotification]
        let fetchedAt: Date
    }

    /// The inboxes with something to mark read, as they are on screen right now. Taken for all
    /// accounts at once, because a poll can finish while one of them waits for its turn.
    private func unreadInboxes() -> [ListedInbox] {
        accounts.filter { accountFilter == nil || $0.id == accountFilter }.compactMap { account in
            let threads = notifications.filter { $0.account.id == account.id }
            guard threads.contains(where: \.notification.unread),
                  let fetchedAt = inboxFetchedAt[account.id] else { return nil }
            return ListedInbox(account: account, threads: threads, fetchedAt: fetchedAt)
        }
    }

    /// Take threads that were just marked read out of the banner baseline: whatever happens in one
    /// from now on is news again.
    func forgetUnread(_ threads: [AccountNotification]) {
        for thread in threads {
            inboxBaselines[thread.account.id]?.unread.removeValue(forKey: thread.notification.id)
        }
    }

    // MARK: - Sections

    /// Diff freshly-loaded section items against the baseline and post a banner per new PR/issue,
    /// then advance the per-`(account, query)` baseline. Only successfully-loaded `(account, query)`
    /// slices are touched; failed ones keep their previous baseline entries so recovery is quiet.
    func notifyNewSectionItems(loads: [Account.ID: AccountLoad], queries: [SearchQuery.Section]) {
        let runnable = queries.filter(\.isRunnable)
        let runnableIDs = Set(runnable.map(\.id))
        // A query that no longer runs is forgotten, so it starts over if it ever comes back.
        var baselines = sectionBaselines.filter { runnableIDs.contains($0.key.queryID) }
        // New only if unseen across *every* section last poll, deduped within this poll.
        var knownKeys = sectionBaselines.values.reduce(into: Set<String>()) { $0.formUnion($1.itemKeys) }
        var candidates: [AccountItem] = []
        var didLoadAnySection = false

        for account in accounts {
            guard let load = loads[account.id] else { continue }
            for query in runnable {
                // A missing key means the query failed for this account — leave its baseline slice
                // intact and don't seed it, so it can't drop out and re-fire on recovery.
                guard let answer = load.sections[query.id] else { continue }
                didLoadAnySection = true
                let slice = SectionKey(accountID: account.id, queryID: query.id)
                let previous = sectionBaselines[slice].flatMap { $0.query == query.query ? $0 : nil }
                baselines[slice] = Self.nextBaseline(for: query, account: account, answer: answer, after: previous)

                // The first answer to a question seeds silently, and so does the one after it if the
                // first was incomplete.
                guard previous?.isSeeded == true else { continue }
                for issue in answer.items {
                    let itemKey = NotificationDiff.sectionItemKey(account: account, issue: issue)
                    guard knownKeys.insert(itemKey).inserted else { continue }
                    candidates.append(AccountItem(account: account, issue: issue))
                }
            }
        }

        sectionBaselines = baselines
        postSectionBanners(candidates, didLoadAnySection: didLoadAnySection)
    }

    /// What to compare a section slice's next answer with. An incomplete answer says nothing about
    /// the items it leaves out, so those stay known instead of coming back as new. For the same reason
    /// it isn't enough to start from. Two are, because a search that is too broad never gets a
    /// complete one, and would otherwise stay silent for good.
    private static func nextBaseline(
        for query: SearchQuery.Section,
        account: Account,
        answer: SearchResponse,
        after previous: SectionBaseline?
    )
    -> SectionBaseline {
        let keys = Set(answer.items.map { NotificationDiff.sectionItemKey(account: account, issue: $0) })
        guard answer.isIncomplete else {
            return SectionBaseline(query: query.query, itemKeys: keys, isSeeded: true)
        }
        return SectionBaseline(
            query: query.query,
            itemKeys: keys.union(previous?.itemKeys ?? []),
            isSeeded: previous != nil
        )
    }

    /// Emit a banner for each genuinely-new section item, applying the recency gate, and advance
    /// the poll marker. Split out of `notifyNewSectionItems` so the diff/baseline math stays within
    /// the lint complexity budget.
    ///
    /// The recency gate guards against a dormant item churning back into the capped, eventually-
    /// consistent fetch window *between consecutive polls*. It only holds up when the previous poll
    /// was itself recent: after a long gap (system sleep, network outage, polling turned off) the
    /// baseline diff is the honest "new since we last looked" signal, so gating by age would wrongly
    /// drop a genuinely-new item whose activity predates the gap. Skip the gate when the gap exceeds
    /// the window. Only successful polls advance the marker, so a run of failed polls during an
    /// outage can't make the next recovery look "recent".
    private func postSectionBanners(_ candidates: [AccountItem], didLoadAnySection: Bool) {
        let now = Date()
        let gateActive = lastSectionPollDate
            .map { now.timeIntervalSince($0) <= NotificationDiff.recencyWindow } ?? false
        if didLoadAnySection { lastSectionPollDate = now }

        guard notificationsEnabled, notifySections else { return }
        for item in candidates where !gateActive || NotificationDiff.isRecentlyActive(item.issue, now: now) {
            let issue = item.issue
            notifier?.post(
                title: issue.isPullRequest ? "New pull request" : "New issue",
                body: "\(issue.repositorySlug) #\(issue.number): \(issue.title)",
                url: URL(string: issue.htmlURL)
            )
        }
    }

    // MARK: - Inbox

    /// Post a banner per inbox thread with news since the last look, then advance the account's
    /// baseline. Only for accounts whose inbox fetch succeeded, so a failed poll doesn't make old
    /// threads look new.
    func notifyNewInboxItems(loads: [Account.ID: AccountLoad]) {
        var candidates: [AccountNotification] = []

        for account in accounts {
            guard let load = loads[account.id], load.notificationsSucceeded else { continue }
            let previous = inboxBaselines[account.id]
            inboxBaselines[account.id] = NotificationDiff.nextBaseline(previous: previous, threads: load.notifications)

            guard let previous else { continue } // first load seeds silently
            candidates += NotificationDiff.newNotifications(since: previous, in: load.notifications)
                .map { AccountNotification(account: account, notification: $0) }
        }

        guard notificationsEnabled, notifyInbox else { return }
        for item in candidates {
            notifier?.post(
                title: item.notification.repository.fullName,
                body: item.notification.subject.title,
                url: item.notification.htmlURL(apiBaseURL: item.account.apiBaseURL)
            )
        }
    }

    // MARK: - CI checks

    /// Post a banner when a PR's CI reaches a new terminal pass/fail state, then advance the
    /// per-`(account, PR)` baseline. The `previous == nil` guard in `checkStatusChanged` keeps the
    /// first observation quiet, so this needs no separate seeding gate.
    func notifyCheckStatusChange(key: PRCheckKey, pr: SearchIssue, new: NotificationDiff.CheckBaseline) {
        let previous = checkBaselines[key]
        if notificationsEnabled, notifyChecks, NotificationDiff.checkStatusChanged(previous: previous, new: new) {
            let passed = new.status == .success
            notifier?.post(
                title: passed ? "CI passed" : "CI failed",
                body: "\(pr.repositorySlug) #\(pr.number): \(pr.title)",
                url: URL(string: pr.htmlURL)
            )
        }
        checkBaselines[key] = NotificationDiff.nextBaseline(previous: previous, new: new)
    }

    // MARK: - Authorization

    /// Re-read OS authorization and publish it for the Settings UI. No-op when no notifier is
    /// wired (tests/previews without one).
    func refreshNotificationAuthStatus() async {
        guard let notifier else { return }
        notificationAuthStatus = await notifier.authorizationStatus()
    }

    /// Prompt the OS permission dialog (a no-op banner-wise if already decided), then re-read
    /// the resulting status so the UI reflects the user's choice.
    func requestNotificationAuthorization() async {
        guard let notifier else { return }
        await notifier.requestAuthorization()
        notificationAuthStatus = await notifier.authorizationStatus()
    }

    /// Post a sample banner through the real notifier so the user can verify end-to-end delivery.
    func sendTestNotification() {
        notifier?.post(title: "gbar test notification", body: "Notifications are working.", url: nil)
    }

    // MARK: - Baseline lifecycle

    /// Wipe every notification baseline — used on sign-out so the next sign-in re-seeds silently.
    /// What each token turned out not to see goes with it.
    func resetNotificationBaselines() {
        inboxFetchedAt = [:]
        inboxInaccessibleAccounts = []
        ssoLimitedAccounts = []
        sectionBaselines = [:]
        inboxBaselines = [:]
        checkBaselines = [:]
        lastSectionPollDate = nil
    }

    /// Drop one account's baseline entries — used when removing a single account so re-adding it
    /// re-seeds silently and nothing of it is left behind.
    func pruneNotificationBaselines(accountID: Account.ID) {
        inboxFetchedAt[accountID] = nil
        inboxInaccessibleAccounts.remove(accountID)
        ssoLimitedAccounts.remove(accountID)
        sectionBaselines = sectionBaselines.filter { $0.key.accountID != accountID }
        inboxBaselines[accountID] = nil
        checkBaselines = checkBaselines.filter { $0.key.accountID != accountID }
    }
}
