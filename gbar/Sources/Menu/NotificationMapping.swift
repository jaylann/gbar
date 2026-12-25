import Foundation

/// Bridges the wire model (`GitHubNotification`) to the design-system row model
/// (`NotificationRow.Model`) and derives a best-effort browser URL. Kept out of both the
/// model and the view so the mapping vocabulary lives in one place.
extension NotificationRow.Model {
    /// Map a `/notifications` thread into the row's display model. Reason strings and subject
    /// types follow the REST API's vocabulary; unknown values fall back to sensible defaults.
    init(_ notification: GitHubNotification, isStarred: Bool = false) {
        self.init(
            id: notification.id,
            repo: notification.repository.fullName,
            title: notification.subject.title,
            reason: Self.reason(from: notification.reason, subjectType: notification.subject.type),
            date: notification.updatedAt,
            isUnread: notification.unread,
            symbol: Self.symbol(forSubjectType: notification.subject.type),
            isStarred: isStarred
        )
    }

    /// GitHub notification `reason` string → display reason. The others only say why the user gets to
    /// see the thread ("subscribed"), so there the subject decides: a release, or else a comment.
    static func reason(from raw: String, subjectType: String) -> Reason {
        switch raw {
        case "review_requested": .reviewRequested
        case "mention": .mention
        case "assign": .assigned
        case "state_change": .stateChange
        case "ci_activity": .ciActivity
        case "comment": .commented
        default: subjectType == "Release" ? .released : .commented
        }
    }

    /// Subject `type` string → SF Symbol name. Unknown types fall back to the bell.
    static func symbol(forSubjectType type: String) -> String {
        switch type {
        case "PullRequest": "arrow.triangle.pull"
        case "Issue": "smallcircle.circle"
        default: "bell"
        }
    }
}

extension GitHubNotification {
    /// Browser URL for the thread, on the web host derived from `apiBaseURL` (via
    /// `AppConfig.webBaseURL`, so Enterprise hosts work). It leads to the subject itself where
    /// GitHub names one with a page of its own, otherwise to the page that lists it, and at worst
    /// to the repo, so a click always goes somewhere. Menu rows and desktop banners share it.
    func htmlURL(apiBaseURL: URL) -> URL? {
        let path = switch subject.type {
        // The API's `/releases/<id>` is a 404 on the web, where releases go by tag.
        case "Release": repository.fullName + "/releases"
        case "CheckSuite": repository.fullName + "/actions"
        case "Discussion": subjectPath ?? repository.fullName + "/discussions"
        default: subjectPath ?? repository.fullName
        }
        var components = URLComponents(url: AppConfig.webBaseURL(forAPI: apiBaseURL), resolvingAgainstBaseURL: false)
        components?.path = "/" + path
        return components?.url
    }

    /// The web path of `subject.url`, nil if there is none or it isn't about a repo.
    /// `subject.url` is an API URL (`{apiBase}/repos/{owner}/{name}/pulls/{n}`): keep only the
    /// `/repos/`-onward segments, which the web UI shares except for `pulls`→`pull`. Note: a
    /// comment's own anchor would need the API `latest_comment_url`, deferred.
    private var subjectPath: String? {
        guard let raw = subject.url,
              let apiURL = URL(string: raw),
              let reposRange = apiURL.path.range(of: "/repos/")
        else { return nil }

        // Rewrite only the resource-type segment (owner/repo/<type>/…), not every "pulls" in the
        // path: a string replace over the whole tail also rewrites an owner, repo, or branch that
        // happens to be named "pulls". Segment 2 is the resource type — map only it, "pulls"→"pull".
        var segments = apiURL.path[reposRange.upperBound...]
            .split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        if segments.count > 2, segments[2] == "pulls" {
            segments[2] = "pull"
        }
        return segments.joined(separator: "/")
    }
}
