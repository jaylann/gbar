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

    /// The threads worth a banner: unread, and touched after `threshold`, the newest activity seen
    /// at the last look. Going by time rather than by which threads were listed before matters at
    /// both ends of the list. An old thread that moves up onto the page because a newer one was read
    /// is no news, and a reply to a thread that was just marked read is.
    static func newNotifications(
        after threshold: Date,
        in threads: [GitHubNotification]
    )
    -> [GitHubNotification] {
        threads.filter { $0.unread && $0.updatedAt > threshold }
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
