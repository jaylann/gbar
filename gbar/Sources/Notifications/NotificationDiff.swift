import Foundation

/// Pure, side-effect-free diffing for desktop notifications. Deliberately kept apart from
/// `NotificationService` (which needs `UNUserNotificationCenter`) and from `AppStore` (which
/// owns the stateful, account-aware baselines) so the "what changed since the last poll" set
/// math is unit-testable in isolation.
///
/// Baselines are kept per account so identical numeric/string ids on two different hosts never
/// collide (a PR `#42` on github.com is not `#42` on an Enterprise host). Baseline advancement,
/// per-account seeding, and the on/off toggles live in `AppStore`.
enum NotificationDiff {
    // MARK: - Inbox

    /// What an inbox looked like at the last look.
    struct InboxBaseline {
        /// The newest activity seen. It only ever moves forward.
        let threshold: Date
        /// The threads that were unread, each with the latest comment it had. One that gets marked
        /// read is taken out (see `AppStore.forgetUnread`), so that anything after that is news.
        var unread: [GitHubNotification.ID: String?]
    }

    /// The threads worth a banner. They are unread and were touched since the last look, and:
    /// - they weren't unread then, or
    /// - they were, but have a new comment. Without one, somebody only edited something. Bots do that
    ///   all the time to keep a deploy's progress or the test coverage up to date.
    ///
    /// The time matters because the list is a page: an old thread that moves up onto it when a newer
    /// one is read wasn't there before either, but is no news.
    static func newNotifications(since last: InboxBaseline, in threads: [GitHubNotification]) -> [GitHubNotification] {
        threads.filter { thread in
            guard thread.unread, thread.updatedAt > last.threshold else { return false }
            guard let knownComment = last.unread[thread.id] else { return true }
            return thread.subject.latestCommentURL != knownComment
        }
    }

    /// The baseline to compare the next look with. An inbox that starts out empty gets the oldest
    /// possible threshold: whatever comes first is new.
    static func nextBaseline(previous: InboxBaseline?, threads: [GitHubNotification]) -> InboxBaseline {
        InboxBaseline(
            threshold: threads.map(\.updatedAt).reduce(previous?.threshold ?? .distantPast, max),
            unread: threads.filter(\.unread).reduce(into: [:]) { $0[$1.id] = .some($1.subject.latestCommentURL) }
        )
    }

    // MARK: - Sections

    /// Composite baseline key for one section item: `"<account.id>\n<issue.id>"`. Shared across
    /// every section, so an item appearing in two sections dedupes to one banner.
    static func sectionItemKey(account: Account, issue: SearchIssue) -> String {
        "\(account.id)\n\(issue.id)"
    }

    /// How recently an item must have been active to be worth a "new PR/issue" banner. A backstop
    /// against the fetch window (`/search/issues` is capped and eventually-consistent): even if a
    /// long-dormant item transiently churns into the fetched page and reads as unseen, a banner for
    /// something last touched beyond this window is never wanted. The caller only applies this gate
    /// when the previous poll was itself within the window (see `notifyNewSectionItems`), so an item
    /// that legitimately predates a long polling gap — sleep, outage, notifications off — is still
    /// bannered on recovery rather than dropped for being old.
    static let recencyWindow: TimeInterval = 24 * 60 * 60

    /// Whether an item's last activity (`updatedAt`, falling back to `createdAt`) is within
    /// `window` of `now` — the recency gate for section banners. Future timestamps (clock skew)
    /// count as recent.
    static func isRecentlyActive(_ issue: SearchIssue, now: Date, window: TimeInterval = recencyWindow) -> Bool {
        now.timeIntervalSince(issue.updatedAt ?? issue.createdAt) <= window
    }

    // MARK: - CI status

    /// What a PR's CI looked like at some point: the rolled-up status and the commit it is about.
    struct CheckBaseline: Equatable {
        let status: CIStatus
        let headSHA: String
    }

    /// Whether a PR's CI status changed in a way worth a banner: it reached a terminal
    /// success/failure that we haven't seen for this commit. A second failure on a new commit is
    /// one, even if we never saw the runs in between. Pending/neutral churn and the first-ever
    /// observation (`previous == nil`) stay quiet, so a fresh hydration or a newly-appeared PR
    /// doesn't spam.
    static func checkStatusChanged(previous: CheckBaseline?, new: CheckBaseline) -> Bool {
        guard new.status == .success || new.status == .failure else { return false }
        guard let previous else { return false }
        return previous != new
    }

    /// The baseline to compare the next observation with. `.neutral` (everything skipped, or a list
    /// we couldn't read to the end) is no result, so on the same commit it doesn't replace one:
    /// otherwise the pass before it would be announced again after it.
    static func nextBaseline(previous: CheckBaseline?, new: CheckBaseline) -> CheckBaseline {
        guard new.status == .neutral, let previous, previous.headSHA == new.headSHA else { return new }
        return previous
    }
}
